public import Errors
internal import AppKit
internal import Concurrency
internal import Files
internal import Foundation
public import KeyLayout
public import System
internal import WindowServer
internal import os

// --- [MODELS] --------------------------------------------------------------------------

public struct HotKeyBinding: Equatable, Hashable, Sendable {
    public let id: String
    public let shortcut: SystemShortcut
    public let allowReserved: Bool

    public init(id: String, shortcut: SystemShortcut, allowReserved: Bool = false) {
        self.id = id
        self.shortcut = shortcut
        self.allowReserved = allowReserved
    }
}

public struct HotkeyPolicy: Equatable, Sendable {
    public let reservedCacheTTL: Duration

    public static let `default` = Self()

    public init(reservedCacheTTL: Duration = .seconds(30)) {
        self.reservedCacheTTL = max(.zero, reservedCacheTTL)
    }
}

public struct SymbolicHotKeyJournalEntry: Codable, Equatable, Hashable, Sendable {
    public let hotKeyID: UInt32
    public let wasEnabled: Bool

    public init(hotKeyID: UInt32, wasEnabled: Bool) {
        self.hotKeyID = hotKeyID
        self.wasEnabled = wasEnabled
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
package struct HotKeyClient {
    package var reservedShortcuts: @MainActor () throws(DomainError<KeyLayoutReason>) -> Set<SystemShortcut>
    package var isSecureInputActive: @MainActor () -> Bool
    package var setSuspended: @MainActor (Bool) -> Void
    package var isSymbolicHotKeyEnabled: @MainActor (UInt32) -> Bool
    package var setSymbolicHotKey: @MainActor (UInt32, Bool) -> Bool
    package var register:
        @MainActor (
            SystemShortcut,
            @escaping @MainActor @Sendable (GlobalHotKeyEventKind) -> Void,
        ) throws(DomainError<KeyLayoutReason>) -> AnyObject

    package init(
        reservedShortcuts: @escaping @MainActor () throws(DomainError<KeyLayoutReason>) -> Set<SystemShortcut> = { [] },
        isSecureInputActive: @escaping @MainActor () -> Bool = { false },
        setSuspended: @escaping @MainActor (Bool) -> Void = { _ in },
        isSymbolicHotKeyEnabled: @escaping @MainActor (UInt32) -> Bool = { _ in false },
        setSymbolicHotKey: @escaping @MainActor (UInt32, Bool) -> Bool = { _, _ in false },
        register:
            @escaping @MainActor (
                SystemShortcut,
                @escaping @MainActor @Sendable (GlobalHotKeyEventKind) -> Void,
            ) throws(DomainError<KeyLayoutReason>) -> AnyObject = { _, _ in NSObject() },
    ) {
        self.reservedShortcuts = reservedShortcuts
        self.isSecureInputActive = isSecureInputActive
        self.setSuspended = setSuspended
        self.isSymbolicHotKeyEnabled = isSymbolicHotKeyEnabled
        self.setSymbolicHotKey = setSymbolicHotKey
        self.register = register
    }

    package static let carbon = Self(
        reservedShortcuts: { () throws(DomainError<KeyLayoutReason>) -> Set<SystemShortcut> in
            try KeyboardLayout.reservedShortcuts
        },
        isSecureInputActive: {
            isSecureInputEnabled()
        },
        setSuspended: { suspended in
            GlobalHotKey.isSuspended = suspended
        },
        isSymbolicHotKeyEnabled: { hotKeyID in
            SymbolicHotKeys.isEnabled(hotKeyID)
        },
        setSymbolicHotKey: { hotKeyID, enabled in
            (try? SymbolicHotKeys.setEnabled(hotKeyID, enabled: enabled)) != nil
        },
        register: { shortcut, handler throws(DomainError<KeyLayoutReason>) -> AnyObject in
            try GlobalHotKey(shortcut: shortcut, handler: handler)
        },
    )
}

@MainActor
public final class HotkeyRegistrar {
    // --- [ENTRY]

    private struct ActiveEntry {
        let binding: HotKeyBinding
        let token: AnyObject
    }

    // --- [PROPERTIES]

    private let client: HotKeyClient
    private let clockNow: @MainActor @Sendable () -> Duration
    private let isMenuTrackingActive: @MainActor @Sendable () -> Bool
    private let policy: HotkeyPolicy
    private let journal: AtomicJournal<SymbolicHotKeyJournalEntry>?
    private var entries: [String: ActiveEntry] = [:]
    private var cachedReserved: (shortcuts: Set<SystemShortcut>, fetchedAt: Duration)?
    private var takenOverSymbolicHotKeys: [SymbolicHotKeyJournalEntry] = []
    private var secureInputActive = false
    private nonisolated let broadcaster = Broadcast<InputEvent>()
    public private(set) var isSuspended = false

    // --- [INITIALIZATION]

    public convenience init(stateDirectory: FilePath? = nil, policy: HotkeyPolicy = .default) {
        self.init(client: .carbon, stateDirectory: stateDirectory, policy: policy)
    }

    package init(
        client: HotKeyClient,
        stateDirectory: FilePath? = nil,
        policy: HotkeyPolicy = .default,
        clockNow: @escaping @MainActor @Sendable () -> Duration = {
            .nanoseconds(Int64(ProcessInfo.processInfo.systemUptime * 1_000_000_000))
        },
        isMenuTrackingActive: @escaping @MainActor @Sendable () -> Bool = {
            RunLoop.current.currentMode == .eventTracking
        },
    ) {
        self.client = client
        self.policy = policy
        self.journal = stateDirectory.map { directory in AtomicJournal(path: directory.appending("hotkeys-journal.json")) }
        self.clockNow = clockNow
        self.isMenuTrackingActive = isMenuTrackingActive
    }

    isolated deinit {
        entries.removeAll()
        client.setSuspended(false)
        do {
            try restoreSymbolicHotKeys()
        } catch {
            Logger().error("Failed to save symbolic hotkey restoration: \(error.localizedDescription)")
        }
    }

    // --- [REGISTRATION]

    public var registeredBindings: [HotKeyBinding] {
        entries.values.map(\.binding).sorted(using: KeyPathComparator(\.id))
    }

    public func register(_ binding: HotKeyBinding) throws(DomainError<DesktopInputReason>) {
        if entries[binding.id]?.binding == binding {
            return
        }
        if let duplicate = entries.values.first(where: { entry in
            entry.binding.id != binding.id && entry.binding.shortcut == binding.shortcut
        }) {
            throw DomainError<DesktopInputReason>(subject: "binding \(duplicate.binding.id)", reason: .duplicateBinding(binding.shortcut))
        }
        if !binding.allowReserved {
            let reserved = try resolveReservedShortcuts()
            if reserved.contains(binding.shortcut) {
                throw DomainError<DesktopInputReason>(subject: "binding \(binding.id)", reason: .reservedShortcut(binding.shortcut))
            }
        }

        entries.removeValue(forKey: binding.id)
        entries[binding.id] = ActiveEntry(
            binding: binding,
            token: try registerClientToken(id: binding.id, shortcut: binding.shortcut),
        )
    }

    public func unregister(id: String) {
        entries.removeValue(forKey: id)
    }

    public func unregisterAll() {
        entries.removeAll(keepingCapacity: true)
    }

    public func invalidateReservedShortcutsCache() {
        cachedReserved = nil
    }

    public func reconcile(_ desired: [HotKeyBinding]) throws(DomainError<DesktopInputReason>) {
        let desiredIDs = Set(desired.map(\.id))
        entries = entries.filter { id, _ in desiredIDs.contains(id) }
        for binding in desired {
            try register(binding)
        }
    }

    // --- [SYMBOLIC_HOTKEYS]

    public func takeOverSymbolicHotKeys(_ hotKeyIDs: [UInt32]) throws(DomainError<DesktopInputReason>) {
        guard !hotKeyIDs.isEmpty else { return }
        let prior = try loadSymbolicJournal() + takenOverSymbolicHotKeys
        let captured = Set(hotKeyIDs).sorted().map { id in
            SymbolicHotKeyJournalEntry(hotKeyID: id, wasEnabled: client.isSymbolicHotKeyEnabled(id))
        }
        let combined = Self.deduplicated(prior + captured)
        try persistSymbolicJournal(combined)
        takenOverSymbolicHotKeys = combined
        for entry in captured where entry.wasEnabled {
            _ = client.setSymbolicHotKey(entry.hotKeyID, false)
        }
    }

    public func restoreSymbolicHotKeys() throws(DomainError<DesktopInputReason>) {
        _ = try restoreSymbolicJournal(takenOverSymbolicHotKeys)
    }

    public func recoverPendingSymbolicHotKeyJournal() throws(DomainError<DesktopInputReason>) -> [UInt32] {
        let loaded = try loadSymbolicJournal()
        return try restoreSymbolicJournal(Self.deduplicated(loaded + takenOverSymbolicHotKeys))
    }

    private static func deduplicated(_ entries: [SymbolicHotKeyJournalEntry]) -> [SymbolicHotKeyJournalEntry] {
        Dictionary(entries.map { entry in (entry.hotKeyID, entry) }, uniquingKeysWith: { original, _ in original })
            .values.sorted(using: KeyPathComparator(\.hotKeyID))
    }

    private func restoreSymbolicJournal(_ pending: [SymbolicHotKeyJournalEntry]) throws(DomainError<DesktopInputReason>) -> [UInt32] {
        guard !pending.isEmpty else { return [] }
        let outcomes = pending.map { entry in
            (entry: entry, restored: client.setSymbolicHotKey(entry.hotKeyID, entry.wasEnabled))
        }
        let failed = outcomes.filter { outcome in !outcome.restored }.map(\.entry)
        try persistSymbolicJournal(failed)
        takenOverSymbolicHotKeys = failed
        return outcomes.filter(\.restored).map(\.entry.hotKeyID)
    }

    // --- [SUSPENSION]

    public func suspend() {
        isSuspended = true
        client.setSuspended(true)
    }

    public func resume() {
        isSuspended = false
        client.setSuspended(false)
    }

    // --- [EVENTS]

    public func events() -> AsyncStream<InputEvent> {
        broadcaster.stream()
    }

    private func registerClientToken(id: String, shortcut: SystemShortcut) throws(DomainError<DesktopInputReason>) -> AnyObject {
        do throws(DomainError<KeyLayoutReason>) {
            return try client.register(shortcut) { [weak self] kind in
                self?.emitHotKey(bindingID: id, shortcut: shortcut, kind: kind)
            }
        } catch {
            throw DomainError<DesktopInputReason>(error)
        }
    }

    private func resolveReservedShortcuts() throws(DomainError<DesktopInputReason>) -> Set<SystemShortcut> {
        let now = clockNow()
        if let cached = cachedReserved, now - cached.fetchedAt < policy.reservedCacheTTL {
            return cached.shortcuts
        }
        do throws(DomainError<KeyLayoutReason>) {
            let fetched = try client.reservedShortcuts()
            cachedReserved = (fetched, now)
            return fetched
        } catch {
            throw DomainError<DesktopInputReason>(error)
        }
    }

    private func loadSymbolicJournal() throws(DomainError<DesktopInputReason>) -> [SymbolicHotKeyJournalEntry] {
        guard let journal else { return [] }
        do throws(DomainError<FileReason>) {
            return try journal.load()
        } catch {
            throw DomainError<DesktopInputReason>(subject: journal.path.string, reason: .foundation(error as NSError))
        }
    }

    private func persistSymbolicJournal(_ entries: [SymbolicHotKeyJournalEntry]) throws(DomainError<DesktopInputReason>) {
        guard let journal else { return }
        do throws(DomainError<FileReason>) {
            try journal.save(entries)
        } catch {
            throw DomainError<DesktopInputReason>(subject: journal.path.string, reason: .foundation(error as NSError))
        }
    }

    private func emitHotKey(bindingID: String, shortcut: SystemShortcut, kind: GlobalHotKeyEventKind) {
        guard !isSuspended, !isMenuTrackingActive() else { return }
        let enabled = client.isSecureInputActive()
        if enabled != secureInputActive {
            secureInputActive = enabled
            broadcaster.yield(.secureInputChanged(enabled: enabled))
        }
        broadcaster.yield(.hotKey(bindingID: bindingID, event: GlobalHotKeyEvent(shortcut: shortcut, kind: kind)))
    }
}
