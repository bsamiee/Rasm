internal import Algorithms
public import AppKit
import Carbon.HIToolbox
import CoreGraphics
public import Foundation
import IOKit.hidsystem
internal import OrderedCollections
internal import Search
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

public struct PhysicalShortcut: Hashable, Sendable {
    // --- [CHORD]

    public let keyCodes: Set<UInt16>
    public let modifiers: NSEvent.ModifierFlags

    public init?(keyCodes: Set<UInt16>, modifiers: NSEvent.ModifierFlags) {
        let flags = Self.normalizedModifiers(modifiers)
        guard keyCodes.allSatisfy({ !Self.isModifier($0) }), !keyCodes.isEmpty || !flags.isEmpty else { return nil }
        self.keyCodes = keyCodes
        self.modifiers = flags
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(keyCodes)
        hasher.combine(modifiers.rawValue)
    }

    // --- [MODIFIERS]

    static let functionKey = UInt16(kVK_Function)
    private static let modifierPairs: [(aggregate: NSEvent.ModifierFlags, left: (key: Int, mask: UInt), right: (key: Int, mask: UInt))] = [
        (.control, (kVK_Control, UInt(NX_DEVICELCTLKEYMASK)), (kVK_RightControl, UInt(NX_DEVICERCTLKEYMASK))),
        (.option, (kVK_Option, UInt(NX_DEVICELALTKEYMASK)), (kVK_RightOption, UInt(NX_DEVICERALTKEYMASK))),
        (.shift, (kVK_Shift, UInt(NX_DEVICELSHIFTKEYMASK)), (kVK_RightShift, UInt(NX_DEVICERSHIFTKEYMASK))),
        (.command, (kVK_Command, UInt(NX_DEVICELCMDKEYMASK)), (kVK_RightCommand, UInt(NX_DEVICERCMDKEYMASK))),
    ]
    static let aggregateModifiers = modifierPairs.reduce(into: NSEvent.ModifierFlags.function) { flags, pair in flags.insert(pair.aggregate) }
    private static let sideModifiers = NSEvent.ModifierFlags(rawValue: modifierPairs.reduce(0) { mask, pair in mask | pair.left.mask | pair.right.mask })
    static let trackedModifiers = aggregateModifiers.union(sideModifiers)

    fileprivate var matchModifiers: [NSEvent.ModifierFlags] {
        Self.modifierPairs.reduce(into: [modifiers]) { candidates, pair in
            let sides = NSEvent.ModifierFlags(rawValue: pair.left.mask | pair.right.mask)
            guard !modifiers.isDisjoint(with: sides) else { return }
            candidates.append(contentsOf: candidates.map { candidate in candidate.subtracting(sides) })
        }
    }

    fileprivate var specificity: Int {
        Self.modifierPairs.count { pair in modifiers.rawValue & (pair.left.mask | pair.right.mask) != 0 }
    }

    private static func isModifier(_ code: UInt16) -> Bool {
        code == functionKey || Int(code) == kVK_CapsLock || modifierPairs.contains { pair in pair.left.key == Int(code) || pair.right.key == Int(code) }
    }

    static func normalizedModifiers(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        modifierPairs.reduce(into: flags.intersection(trackedModifiers)) { normalized, pair in
            if flags.rawValue & (pair.left.mask | pair.right.mask) != 0 { normalized.insert(pair.aggregate) }
        }
    }

    static func modifierGain(for key: UInt16, from previous: NSEvent.ModifierFlags, to current: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        let gained = current.subtracting(previous)
        if key == functionKey { return gained.intersection(.function) }
        guard let pair = modifierPairs.first(where: { pair in pair.left.key == Int(key) || pair.right.key == Int(key) }) else { return [] }
        let sides = NSEvent.ModifierFlags(rawValue: pair.left.mask | pair.right.mask)
        let side = NSEvent.ModifierFlags(rawValue: pair.left.key == Int(key) ? pair.left.mask : pair.right.mask)
        if current.isDisjoint(with: sides) { return gained.intersection(pair.aggregate) }
        return gained.contains(side) ? gained.intersection(side.union(pair.aggregate)) : []
    }
}

public struct InterfaceCommand<ID: Hashable & Sendable>: Identifiable, Sendable {
    // --- [DEFINITION]

    public let id: ID
    public let title: String
    public let subtitle: String?
    public let systemImage: String?
    public let keywords: [String]
    public let role: ButtonRole?
    public let shortcut: KeyboardShortcut?
    public let isEnabled: Bool
    private let action: @MainActor @Sendable () -> Void

    public init(
        id: ID,
        title: String,
        subtitle: String? = nil,
        systemImage: String? = nil,
        keywords: [String] = [],
        role: ButtonRole? = nil,
        shortcut: KeyboardShortcut? = nil,
        isEnabled: Bool = true,
        action: @escaping @MainActor @Sendable () -> Void,
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.keywords = keywords
        self.role = role
        self.shortcut = shortcut
        self.isEnabled = isEnabled
        self.action = action
    }

    // --- [EXECUTION]

    @MainActor
    @discardableResult
    public func perform() -> Bool {
        guard isEnabled else { return false }
        action()
        return true
    }
}

public struct CommandInventory<ID: Hashable & Sendable>: Sendable {
    // --- [INDEX]

    private let byID: OrderedDictionary<ID, InterfaceCommand<ID>>
    private let bindings: [PhysicalShortcut: (id: ID, ordinal: Int)]
    private let aliases: [PhysicalShortcut: (id: ID, ordinal: Int)]

    public var commands: [InterfaceCommand<ID>] { byID.values.elements }

    public init(
        _ commands: [InterfaceCommand<ID>],
        physicalShortcuts: [(shortcut: PhysicalShortcut, command: ID)] = [],
        aliases: [(shortcut: PhysicalShortcut, command: ID)] = [],
    ) {
        let entries = commands.lazy.map { command in (command.id, command) }
        let index = OrderedDictionary(entries, uniquingKeysWith: { first, _ in first })
        byID = index
        func registrations(_ shortcuts: [(shortcut: PhysicalShortcut, command: ID)]) -> [PhysicalShortcut: (id: ID, ordinal: Int)] {
            let known = shortcuts.enumerated().lazy.compactMap { ordinal, binding -> (PhysicalShortcut, (id: ID, ordinal: Int))? in
                guard index[binding.command] != nil else { return nil }
                return (binding.shortcut, (binding.command, ordinal))
            }
            return Dictionary(known, uniquingKeysWith: { first, _ in first })
        }
        bindings = registrations(physicalShortcuts)
        self.aliases = registrations(aliases)
    }

    public subscript(id: ID) -> InterfaceCommand<ID>? { byID[id] }

    public func command(boundTo shortcut: PhysicalShortcut) -> InterfaceCommand<ID>? {
        bindings[shortcut].flatMap { binding in byID[binding.id] }
    }

    fileprivate var hasPhysicalShortcuts: Bool { !bindings.isEmpty || !aliases.isEmpty }

    fileprivate func command(matching shortcut: PhysicalShortcut, requiringSideGain: NSEvent.ModifierFlags?) -> InterfaceCommand<ID>? {
        let candidates = shortcut.matchModifiers.compactMap { modifiers -> PhysicalShortcut? in
            if let requiringSideGain, modifiers.isDisjoint(with: requiringSideGain) { return nil }
            return PhysicalShortcut(keyCodes: shortcut.keyCodes, modifiers: modifiers)
        }
        func best(in tier: [PhysicalShortcut: (id: ID, ordinal: Int)]) -> ID? {
            candidates.lazy.compactMap { candidate -> (id: ID, rank: (Int, Int))? in
                tier[candidate].map { binding in (binding.id, (-candidate.specificity, binding.ordinal)) }
            }
            .min { left, right in left.rank < right.rank }?.id
        }
        let id = best(in: bindings) ?? best(in: aliases)
        return id.flatMap { byID[$0] }
    }

    // --- [DISCOVERY]

    public func results(
        query: String,
        recent: [ID] = [],
        recentLimit: Int? = nil,
        limit: Int? = nil,
        locale: Locale = .current,
        including: (InterfaceCommand<ID>) -> Bool = { _ in true },
    ) -> [InterfaceCommand<ID>] {
        results(matching: SearchMatcher(query, locale: locale), recent: recent, recentLimit: recentLimit, limit: limit, including: including)
    }

    func results(
        matching matcher: @autoclosure () -> SearchMatcher,
        recent: [ID],
        recentLimit: Int?,
        limit: Int?,
        including: (InterfaceCommand<ID>) -> Bool,
    ) -> [InterfaceCommand<ID>] {
        guard limit.map({ $0 > 0 }) ?? true else { return [] }
        let maximum = limit.flatMap { $0 < byID.count ? $0 : nil }
        let matcher = matcher()
        guard matcher.isEmpty else {
            return matcher.ranked(byID.values, limit: maximum) { command in
                guard including(command) else { return nil }
                return (command.title, command.keywords, command.subtitle)
            }
        }
        let budget = min(recentLimit ?? Int.max, maximum ?? Int.max)
        var considered: Set<ID> = []
        var visible: [InterfaceCommand<ID>] = []
        if budget > 0 {
            for id in recent {
                guard let command = byID[id], considered.insert(id).inserted, including(command) else { continue }
                visible.append(command)
                if visible.count == budget { break }
            }
        }
        for command in byID.values {
            if let maximum, visible.count == maximum { break }
            if !considered.contains(command.id), including(command) { visible.append(command) }
        }
        return visible
    }

    public func recording(_ id: ID, in recent: [ID], limit: Int) -> [ID] {
        recentIDs(from: chain(CollectionOfOne(id), recent), limit: limit)
    }

    private func recentIDs(from recent: some Sequence<ID>, limit: Int) -> [ID] {
        guard limit > 0 else { return [] }
        let known = recent.lazy.filter { byID[$0] != nil }.uniqued()
        return Array(known.prefix(limit))
    }
}

struct PhysicalKeys {
    // --- [STATE]

    private var pressed: [UInt16: UInt16] = [:]
    private var lastModifiers: NSEvent.ModifierFlags?

    init(modifiers: NSEvent.ModifierFlags? = nil) {
        lastModifiers = modifiers
    }

    var isEmpty: Bool { pressed.isEmpty }
    var keyCodes: Set<UInt16> { Set(pressed.values) }
    var modifiers: NSEvent.ModifierFlags { lastModifiers ?? [] }

    static var heldModifiers: NSEvent.ModifierFlags {
        var flags = PhysicalShortcut.normalizedModifiers(NSEvent.modifierFlags).subtracting(.function)
        if isFunctionHeld { flags.insert(.function) }
        return flags
    }

    private static var isFunctionHeld: Bool {
        CGEventSource.keyState(.hidSystemState, key: PhysicalShortcut.functionKey)
    }

    // --- [EVENTS]

    mutating func updateModifiers(_ event: NSEvent) -> NSEvent.ModifierFlags {
        let isModifierEvent = event.type == .flagsChanged
        let isFunctionEvent = isModifierEvent && event.keyCode == PhysicalShortcut.functionKey
        let previous = lastModifiers ?? (!isFunctionEvent && Self.isFunctionHeld ? .function : [])
        var current = PhysicalShortcut.normalizedModifiers(event.modifierFlags)
        if !isFunctionEvent, !previous.contains(.function) { current.remove(.function) }
        lastModifiers = current
        return isModifierEvent ? PhysicalShortcut.modifierGain(for: event.keyCode, from: previous, to: current) : []
    }

    mutating func press(_ key: UInt16) -> Bool {
        guard pressed[key] == nil else { return false }
        pressed[key] = modifiers.contains(.function) ? Self.keyBeforeFunctionTranslation(key) : key
        return true
    }

    func rawKey(for key: UInt16) -> UInt16? {
        pressed[key] != nil ? key : pressed.first(where: { entry in entry.value == key })?.key
    }

    mutating func release(_ rawKey: UInt16) {
        pressed.removeValue(forKey: rawKey)
    }

    mutating func releaseAll() {
        pressed.removeAll()
    }

    private static func keyBeforeFunctionTranslation(_ key: UInt16) -> UInt16 {
        switch Int(key) {
            case kVK_Home: UInt16(kVK_LeftArrow)
            case kVK_End: UInt16(kVK_RightArrow)
            case kVK_PageUp: UInt16(kVK_UpArrow)
            case kVK_PageDown: UInt16(kVK_DownArrow)
            case kVK_ForwardDelete: UInt16(kVK_Delete)
            default: key
        }
    }
}

// --- [SERVICES] --------------------------------------------------------------------------

@MainActor
public final class WindowCommandDispatch<ID: Hashable & Sendable> {
    // --- [STATE]

    public var inventory: CommandInventory<ID> {
        didSet { if !inventory.hasPhysicalShortcuts { reset() } }
    }
    private weak var window: NSWindow?
    private var keys = PhysicalKeys()
    private var consumedKeys: Set<UInt16> = []
    private var resignation: NotificationCenter.ObservationToken?

    public init(_ inventory: CommandInventory<ID>, in window: NSWindow) {
        self.inventory = inventory
        self.window = window
        resignation = NotificationCenter.default.addObserver(of: window, for: .didResignKey) { [weak self] _ in
            self?.reset()
        }
    }

    public func reset() {
        keys = PhysicalKeys()
        consumedKeys.removeAll()
    }

    // --- [DISPATCH]

    public func handle(_ event: NSEvent) -> Bool {
        guard inventory.hasPhysicalShortcuts, let window, window.isKeyWindow, event.window === window else { return false }
        let type = event.type
        guard type == .keyDown || type == .keyUp || type == .flagsChanged else { return false }
        let gainedModifiers = keys.updateModifiers(event)
        let requiringSideGain: NSEvent.ModifierFlags?
        switch type {
            case .keyUp:
                if let rawKey = keys.rawKey(for: event.keyCode) {
                    keys.release(rawKey)
                    consumedKeys.remove(rawKey)
                }
                return false
            case .keyDown:
                if event.isARepeat {
                    return keys.rawKey(for: event.keyCode).map { consumedKeys.contains($0) } ?? false
                }
                guard keys.press(event.keyCode) else { return false }
                requiringSideGain = nil
            case .flagsChanged:
                guard !gainedModifiers.isEmpty else { return false }
                requiringSideGain = gainedModifiers.isDisjoint(with: PhysicalShortcut.aggregateModifiers) ? gainedModifiers : nil
            default: return false
        }
        guard let shortcut = PhysicalShortcut(keyCodes: keys.keyCodes, modifiers: keys.modifiers),
            let command = inventory.command(matching: shortcut, requiringSideGain: requiringSideGain), command.isEnabled
        else { return false }
        if type == .keyDown { consumedKeys.insert(event.keyCode) }
        return command.perform()
    }
}
