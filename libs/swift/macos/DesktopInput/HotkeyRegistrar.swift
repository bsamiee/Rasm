internal import AppKit
internal import Files
public import Foundation
public import KeyLayout
internal import PrivateSPI.SkyLightProcesses
internal import Synchronization
public import System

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
    package var reservedShortcuts: @MainActor () throws(KeyLayoutError) -> Set<SystemShortcut>
    package var isSecureInputActive: @MainActor () -> Bool
    package var setSuspended: @MainActor (Bool) -> Void
    package var isSymbolicHotKeyEnabled: @MainActor (UInt32) -> Bool
    package var setSymbolicHotKey: @MainActor (UInt32, Bool) -> Bool
    package var register:
        @MainActor (
            SystemShortcut,
            @escaping @MainActor @Sendable (GlobalHotKeyEventKind) -> Void,
        ) throws(KeyLayoutError) -> AnyObject

    package init(
        reservedShortcuts: @escaping @MainActor () throws(KeyLayoutError) -> Set<SystemShortcut> = { [] },
        isSecureInputActive: @escaping @MainActor () -> Bool = { false },
        setSuspended: @escaping @MainActor (Bool) -> Void = { _ in },
        isSymbolicHotKeyEnabled: @escaping @MainActor (UInt32) -> Bool = { _ in false },
        setSymbolicHotKey: @escaping @MainActor (UInt32, Bool) -> Bool = { _, _ in false },
        register:
            @escaping @MainActor (
                SystemShortcut,
                @escaping @MainActor @Sendable (GlobalHotKeyEventKind) -> Void,
            ) throws(KeyLayoutError) -> AnyObject = { _, _ in NSObject() },
    ) {
        self.reservedShortcuts = reservedShortcuts
        self.isSecureInputActive = isSecureInputActive
        self.setSuspended = setSuspended
        self.isSymbolicHotKeyEnabled = isSymbolicHotKeyEnabled
        self.setSymbolicHotKey = setSymbolicHotKey
        self.register = register
    }

    package static let carbon = Self(
        reservedShortcuts: { () throws(KeyLayoutError) -> Set<SystemShortcut> in
            try KeyboardLayout.reservedShortcuts
        },
        isSecureInputActive: {
            isSecureInputEnabled()
        },
        setSuspended: { suspended in
            GlobalHotKey.isSuspended = suspended
        },
        isSymbolicHotKeyEnabled: { hotKeyID in
            rasm_sls_symbolic_hotkey_get(hotKeyID)
        },
        setSymbolicHotKey: { hotKeyID, enabled in
            rasm_sls_symbolic_hotkey_set(hotKeyID, enabled) == 0
        },
        register: { shortcut, handler throws(KeyLayoutError) -> AnyObject in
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
    private let reservedCacheTTL: Duration
    private var entries: [String: ActiveEntry] = [:]
    private var cachedReserved: (shortcuts: Set<SystemShortcut>, fetchedAt: Duration)?
    private var takenOverSymbolicHotKeys: [SymbolicHotKeyJournalEntry] = []
    private nonisolated let broadcaster = InputEventBroadcaster()
    public private(set) var isSuspended = false

    // --- [INITIALIZATION]

    public convenience init() {
        self.init(client: .carbon)
    }

    package init(
        client: HotKeyClient,
        reservedCacheTTL: Duration = .seconds(30),
        clockNow: @escaping @MainActor @Sendable () -> Duration = {
            .nanoseconds(Int64(ProcessInfo.processInfo.systemUptime * 1_000_000_000))
        },
        isMenuTrackingActive: @escaping @MainActor @Sendable () -> Bool = {
            RunLoop.current.currentMode == .eventTracking
        },
    ) {
        self.client = client
        self.reservedCacheTTL = max(.zero, reservedCacheTTL)
        self.clockNow = clockNow
        self.isMenuTrackingActive = isMenuTrackingActive
    }

    isolated deinit {
        entries.removeAll()
        client.setSuspended(false)
        for entry in takenOverSymbolicHotKeys {
            _ = client.setSymbolicHotKey(entry.hotKeyID, entry.wasEnabled)
        }
    }

    // --- [REGISTRATION]

    public var registeredBindings: [HotKeyBinding] {
        entries.values.map(\.binding).sorted(using: KeyPathComparator(\.id))
    }

    public func register(_ binding: HotKeyBinding) throws(DesktopInputError) {
        if entries[binding.id]?.binding == binding {
            return
        }
        if let duplicate = entries.values.first(where: { entry in
            entry.binding.id != binding.id && entry.binding.shortcut == binding.shortcut
        }) {
            throw DesktopInputError(subject: "binding \(duplicate.binding.id)", reason: .duplicateBinding(binding.shortcut))
        }
        if !binding.allowReserved {
            let reserved = try resolveReservedShortcuts()
            if reserved.contains(binding.shortcut) {
                throw DesktopInputError(subject: "binding \(binding.id)", reason: .reservedShortcut(binding.shortcut))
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

    public func reconcile(_ desired: [HotKeyBinding]) throws(DesktopInputError) {
        let desiredIDs = Set(desired.map(\.id))
        entries = entries.filter { id, _ in desiredIDs.contains(id) }
        for binding in desired {
            try register(binding)
        }
    }

    // --- [SYMBOLIC_HOTKEYS]

    public func takeOverSymbolicHotKeys(
        _ hotKeyIDs: [UInt32],
        journalURL: URL? = nil,
    ) throws(DesktopInputError) {
        let captured = hotKeyIDs.map { id in
            SymbolicHotKeyJournalEntry(hotKeyID: id, wasEnabled: client.isSymbolicHotKeyEnabled(id))
        }
        if let journalURL {
            try persistSymbolicJournal(captured, to: journalURL)
        }
        takenOverSymbolicHotKeys.append(contentsOf: captured)
        for entry in captured where entry.wasEnabled {
            _ = client.setSymbolicHotKey(entry.hotKeyID, false)
        }
    }

    public func takeOverSymbolicHotKeys(
        _ hotKeyIDs: [UInt32],
        journalPath: FilePath?,
    ) throws(DesktopInputError) {
        try takeOverSymbolicHotKeys(hotKeyIDs, journalURL: journalPath?.url)
    }

    public func restoreSymbolicHotKeys(journalURL: URL? = nil) throws(DesktopInputError) {
        let entriesToRestore = takenOverSymbolicHotKeys
        takenOverSymbolicHotKeys.removeAll()
        for entry in entriesToRestore {
            _ = client.setSymbolicHotKey(entry.hotKeyID, entry.wasEnabled)
        }
        if let journalURL {
            try persistSymbolicJournal([], to: journalURL)
        }
    }

    public func restoreSymbolicHotKeys(journalPath: FilePath?) throws(DesktopInputError) {
        try restoreSymbolicHotKeys(journalURL: journalPath?.url)
    }

    public func recoverPendingSymbolicHotKeyJournal(from journalURL: URL) throws(DesktopInputError) -> [UInt32] {
        let loaded = try loadSymbolicJournal(from: journalURL)
        guard !loaded.isEmpty else { return [] }
        for entry in loaded {
            _ = client.setSymbolicHotKey(entry.hotKeyID, entry.wasEnabled)
        }
        try persistSymbolicJournal([], to: journalURL)
        return loaded.map(\.hotKeyID)
    }

    public func recoverPendingSymbolicHotKeyJournal(from journalPath: FilePath) throws(DesktopInputError) -> [UInt32] {
        try recoverPendingSymbolicHotKeyJournal(from: journalPath.url)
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
        broadcaster.events()
    }

    private func registerClientToken(id: String, shortcut: SystemShortcut) throws(DesktopInputError) -> AnyObject {
        do throws(KeyLayoutError) {
            return try client.register(shortcut) { [weak self] kind in
                self?.emitHotKey(bindingID: id, shortcut: shortcut, kind: kind)
            }
        } catch {
            throw DesktopInputError(error)
        }
    }

    private func resolveReservedShortcuts() throws(DesktopInputError) -> Set<SystemShortcut> {
        let now = clockNow()
        if let cached = cachedReserved, now - cached.fetchedAt < reservedCacheTTL {
            return cached.shortcuts
        }
        do throws(KeyLayoutError) {
            let fetched = try client.reservedShortcuts()
            cachedReserved = (fetched, now)
            return fetched
        } catch {
            throw DesktopInputError(error)
        }
    }

    private func loadSymbolicJournal(from url: URL) throws(DesktopInputError) -> [SymbolicHotKeyJournalEntry] {
        do {
            guard let data = try url.ifPresent({ try Data(contentsOf: url) }) else { return [] }
            return try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: data)
        } catch {
            throw DesktopInputError(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }

    private func persistSymbolicJournal(_ entries: [SymbolicHotKeyJournalEntry], to url: URL) throws(DesktopInputError) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(entries)
            try url.writeAtomically(data)
        } catch {
            throw DesktopInputError(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }

    private func emitHotKey(bindingID: String, shortcut: SystemShortcut, kind: GlobalHotKeyEventKind) {
        guard !isSuspended, !isMenuTrackingActive() else { return }
        if client.isSecureInputActive() {
            broadcaster.yield(.secureInputChanged(enabled: true))
            return
        }
        broadcaster.yield(.hotKey(bindingID: bindingID, event: GlobalHotKeyEvent(shortcut: shortcut, kind: kind)))
    }
}
