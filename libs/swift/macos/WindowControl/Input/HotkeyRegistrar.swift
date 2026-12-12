internal import Algorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Errors
internal import Files
internal import Foundation
internal import IOKit.hid
internal import KeyLayout
internal import OrderedCollections
internal import System
internal import WindowServer
internal import os

// --- [MODELS] --------------------------------------------------------------------------

public struct HIDKeyUsage: RawRepresentable, Hashable, Codable, Sendable {
    public static let escape = Self(page: kHIDPage_KeyboardOrKeypad, usage: kHIDUsage_KeyboardEscape)
    public static let capsLock = Self(page: kHIDPage_KeyboardOrKeypad, usage: kHIDUsage_KeyboardCapsLock)
    public static let f18 = Self(page: kHIDPage_KeyboardOrKeypad, usage: kHIDUsage_KeyboardF18)
    public static let f19 = Self(page: kHIDPage_KeyboardOrKeypad, usage: kHIDUsage_KeyboardF19)
    public static let f20 = Self(page: kHIDPage_KeyboardOrKeypad, usage: kHIDUsage_KeyboardF20)
    public static let rightControl = Self(page: kHIDPage_KeyboardOrKeypad, usage: kHIDUsage_KeyboardRightControl)

    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public init(page: Int, usage: Int) { rawValue = UInt64(page) << 32 | UInt64(usage) }
}

public struct HyperKeyPolicy: Equatable, Sendable {
    public static let `default` = Self()

    public var source = HIDKeyUsage.capsLock
    public var destination = HIDKeyUsage.f18
}

struct HotKeyBinding: Hashable, Sendable {
    let id: UUID
    let shortcut: SystemShortcut
    var allowReserved = false
}

struct SymbolicHotKeyJournalEntry: Codable, Hashable, Sendable {
    let hotKeyID: UInt32
    let wasEnabled: Bool
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor struct HotKeyClient {
    var reservedShortcuts: @MainActor () throws(DomainError<KeyLayoutReason>) -> Set<SystemShortcut>
    var runLoopMode: @MainActor () -> RunLoop.Mode
    var isSymbolicHotKeyEnabled: @MainActor (UInt32) -> Bool
    var setSymbolicHotKey: @MainActor (UInt32, Bool) -> Bool
    var setKeyMapping: @MainActor (UInt64, UInt64?) -> Bool
    var register: @MainActor (SystemShortcut, @escaping @MainActor @Sendable (GlobalHotKeyEventKind) -> Void) throws(DomainError<KeyLayoutReason>) -> AnyObject

    static let carbon = Self(
        reservedShortcuts: { () throws(DomainError<KeyLayoutReason>) in try KeyboardLayout.reservedShortcuts }, runLoopMode: { RunLoop.current.currentMode ?? .default },
        isSymbolicHotKeyEnabled: SymbolicHotKeys.isEnabled, setSymbolicHotKey: { hotKeyID, enabled in Result { try SymbolicHotKeys.setEnabled(hotKeyID, enabled: enabled) }.is(\.success) },
        setKeyMapping: MultitouchDevice.setUserKeyMapping(source:destination:), register: GlobalHotKey.init(shortcut:handler:))
}

@MainActor final class HotkeyRegistrar {
    // --- [STATE]

    private let client: HotKeyClient
    private let journal: AtomicJournal<SymbolicHotKeyJournalEntry>?
    private let broadcast: Broadcast<InputEvent>
    private var registered: OrderedDictionary<HotKeyBinding, AnyObject> = [:]
    private var taken: [SymbolicHotKeyJournalEntry] = []
    private var remapped: HIDKeyUsage?

    var bindings: [HotKeyBinding] { registered.keys.elements }

    init(broadcast: Broadcast<InputEvent>, client: HotKeyClient = .carbon, journal: FilePath? = nil) {
        self.client = client
        self.journal = journal.map { path in AtomicJournal(path: path, encoder: JSONLines.encoder(keyOrder: .sorted), decoder: JSONLines.decoder()) }
        self.broadcast = broadcast
    }

    isolated deinit {
        unregisterAll()
        do { try restoreSymbolicHotKeys() } catch { Logger().error("Failed to restore symbolic hot keys: \(error.localizedDescription)") }
    }

    // --- [BINDINGS]

    func reconcile(_ desired: some Sequence<HotKeyBinding>) throws(DomainError<DesktopInputReason>) {
        let wanted = OrderedSet(desired)
        let fresh = wanted.subtracting(registered.keys)
        let uses = Dictionary(wanted.map { binding in (binding.shortcut, 1) }, uniquingKeysWith: +)
        let checked = fresh.filter { binding in !binding.allowReserved }
        let reserved: Set<SystemShortcut> = checked.isEmpty ? [] : try DomainError<DesktopInputReason>.catching { try client.reservedShortcuts() }
        switch (wanted.first(where: { binding in uses[binding.shortcut, default: 0] > 1 }), checked.first(where: { binding in reserved.contains(binding.shortcut) })) {
        case (let duplicate?, _): throw .init(subject: "binding \(duplicate.id)", reason: .duplicateBinding(duplicate.shortcut))
        case (nil, let claimed?): throw .init(subject: "binding \(claimed.id)", reason: .reservedShortcut(claimed.shortcut))
        case (nil, nil): registered.removeAll { entry in !wanted.contains(entry.key) }
        }
        let tokens = try fresh.map { binding throws(DomainError<DesktopInputReason>) in
            try (binding, DomainError<DesktopInputReason>.catching { try client.register(binding.shortcut) { [weak self] kind in self?.deliver(binding, kind) } })
        }
        registered.merge(tokens) { kept, _ in kept }
    }

    func unregisterAll() {
        registered.removeAll()
        unmap()
    }

    private func deliver(_ binding: HotKeyBinding, _ kind: GlobalHotKeyEventKind) {
        _ = (client.runLoopMode() == .eventTracking ? nil : InputEvent.hotKey(bindingID: binding.id, shortcut: binding.shortcut, kind: kind)).map(broadcast.yield)
    }

    // --- [HYPER_KEY]

    func remap(_ hyperKey: HyperKeyPolicy?) throws(DomainError<DesktopInputReason>) {
        unmap()
        remapped =
            switch hyperKey.map({ key in (key.source, client.setKeyMapping(key.source.rawValue, key.destination.rawValue)) }) {
            case (let source, true): source
            case (_, false): throw .init(subject: "Hyper key", reason: .keyMappingFailed)
            case nil: nil
            }
    }

    private func unmap() {
        remapped = remapped.flatMap { source in client.setKeyMapping(source.rawValue, nil) ? nil : source }
        _ = remapped.map { source in Logger().error("Hyper key mapping of usage \(source.rawValue) was not removed") }
    }

    // --- [SYMBOLIC_HOTKEYS]

    func takeOverSymbolicHotKeys(_ hotKeyIDs: some Sequence<UInt32>) throws(DomainError<DesktopInputReason>) {
        let captured = Set(hotKeyIDs).sorted().map { hotKeyID in SymbolicHotKeyJournalEntry(hotKeyID: hotKeyID, wasEnabled: client.isSymbolicHotKeyEnabled(hotKeyID)) }
        let prior = try pending()
        try record((prior + captured).uniqued(on: \.hotKeyID).sorted(using: KeyPathComparator(\.hotKeyID)), over: prior)
        captured.filter(\.wasEnabled).forEach { entry in _ = client.setSymbolicHotKey(entry.hotKeyID, false) }
    }

    @discardableResult func restoreSymbolicHotKeys() throws(DomainError<DesktopInputReason>) -> [UInt32] {
        let prior = try pending()
        let outcomes = prior.map { entry in (entry: entry, restored: client.setSymbolicHotKey(entry.hotKeyID, entry.wasEnabled)) }
        let (failed, restored) = outcomes.partitioned(by: \.restored)
        try record(failed.map(\.entry), over: prior)
        return restored.map(\.entry.hotKeyID)
    }

    private func pending() throws(DomainError<DesktopInputReason>) -> [SymbolicHotKeyJournalEntry] {
        switch journal {
        case let journal?: try DomainError<DesktopInputReason>.catching(subject: journal.path.string) { try journal.load() }
        case nil: taken
        }
    }

    private func record(_ entries: [SymbolicHotKeyJournalEntry], over prior: [SymbolicHotKeyJournalEntry]) throws(DomainError<DesktopInputReason>) {
        _ = try (entries == prior ? nil : journal).map { journal throws(DomainError<DesktopInputReason>) in
            try DomainError<DesktopInputReason>.catching(subject: journal.path.string) { try journal.save(entries) }
        }
        taken = entries
    }
}
