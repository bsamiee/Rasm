internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Keyboard
internal import System
internal import Testing
internal import TestSupport
@testable internal import WindowControl

// --- [DOUBLES] -------------------------------------------------------------------------

@MainActor private final class TestHotKeyState {
    private final class Token {}

    var reserved: Set<SystemShortcut> = []
    var reservedQueryCount = 0
    var runLoopMode = RunLoop.Mode.default
    var enabledSymbolic: Set<UInt32> = [79]
    var failingSymbolic: Set<UInt32> = []
    var symbolicUpdates: [(id: UInt32, enabled: Bool)] = []
    var keyMappings: [(source: UInt64, destination: UInt64?)] = []
    private var mapped: [HIDKeyUsage: [HIDKeyUsage]] = [:]
    var handlers: [SystemShortcut: @MainActor @Sendable (GlobalHotKeyEventKind) -> Void] = [:]

    func makeClient() -> HotKeyClient {
        HotKeyClient(
            reservedShortcuts: { [self] () throws(DomainError<KeyboardReason>) -> Set<SystemShortcut> in
                reservedQueryCount += 1
                return reserved
            }, runLoopMode: { [self] in runLoopMode }, isSymbolicHotKeyEnabled: { [self] hotKeyID in enabledSymbolic.contains(hotKeyID) },
            setSymbolicHotKey: { [self] hotKeyID, enabled throws(DomainError<DesktopInputReason>) in
                symbolicUpdates.append((hotKeyID, enabled))
                switch failingSymbolic.contains(hotKeyID) {
                case true: throw .init(subject: "symbolic hotkey \(hotKeyID)", reason: .cancelled)
                case false: enabledSymbolic = enabled ? enabledSymbolic.union([hotKeyID]) : enabledSymbolic.subtracting([hotKeyID])
                }
            }, keyMappings: { [self] sources in mapped.filter { entry in sources.contains(entry.key) } },
            replaceKeyMappings: { [self] changes in
                changes.forEach { source, change in
                    keyMappings.append((source.rawValue, change.replacement.first?.rawValue))
                    mapped[source] = change.replacement
                }
            },
            register: { [self] shortcut, handler in
                handlers[shortcut] = handler
                return Token()
            })
    }

    func trigger(_ shortcut: SystemShortcut, kind: GlobalHotKeyEventKind = .pressed) { handlers[shortcut]?(kind) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite @MainActor struct HotkeyRegistrarTests {
    @Test func rejectsReservedAndDuplicateShortcutsAndReconcilesConfigChanges() throws {
        let double = TestHotKeyState()
        let reservedShortcut = SystemShortcut(keyCode: 48, modifiers: [.command])
        let tileLeft = SystemShortcut(keyCode: 123, modifiers: [.control, .option])
        let (reserved, left, duplicate, right) = (
            HotKeyBinding(id: UUID(), shortcut: reservedShortcut), HotKeyBinding(id: UUID(), shortcut: tileLeft), HotKeyBinding(id: UUID(), shortcut: tileLeft),
            HotKeyBinding(id: UUID(), shortcut: SystemShortcut(keyCode: 124, modifiers: [.control, .option]))
        )
        double.reserved = [reservedShortcut]

        let registrar = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient())

        #expect(throws: DomainError<DesktopInputReason>(subject: "binding \(reserved.id)", reason: .reservedShortcut(reservedShortcut))) { try registrar.reconcile([reserved]) }

        try registrar.reconcile([left])
        #expect(throws: DomainError<DesktopInputReason>(subject: "binding \(left.id)", reason: .duplicateBinding(tileLeft))) { try registrar.reconcile([left, duplicate]) }

        try registrar.reconcile([right])
        expectNoDifference(registrar.bindings, [right])
    }

    @Test(.timeLimit(.minutes(1))) func deliversPressAndReleaseOfEachRegisteredBinding() async throws {
        let double = TestHotKeyState()
        let binding = HotKeyBinding(id: UUID(), shortcut: SystemShortcut(keyCode: 18, modifiers: [.control]))
        let events = Broadcast<InputEvent>()
        let registrar = HotkeyRegistrar(broadcast: events, client: double.makeClient())
        try registrar.reconcile([binding])

        let stream = events.stream()
        double.trigger(binding.shortcut, kind: .pressed)
        double.trigger(binding.shortcut, kind: .released)

        let delivered = await Array(stream.prefix(2))
        expectNoDifference(
            delivered, [.hotKey(bindingID: binding.id, shortcut: binding.shortcut, kind: .pressed), .hotKey(bindingID: binding.id, shortcut: binding.shortcut, kind: .released)])
    }

    @Test func remapsHyperKeyAndRemovesOnlyItsSourceUsageOnUnregister() throws {
        let double = TestHotKeyState()
        let registrar = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient())
        try registrar.remap(.default)
        registrar.unregisterAll()
        expectNoDifference(double.keyMappings.map(\.source), [HIDKeyUsage.capsLock.rawValue, HIDKeyUsage.capsLock.rawValue])
        expectNoDifference(double.keyMappings.map(\.destination), [HIDKeyUsage.f18.rawValue, nil])
    }

    @Test(.temporaryDirectory, .timeLimit(.minutes(1))) func checksReservedShortcutsOncePerReconcileSuppressesMenuTrackingAndRecoversSymbolicHotKeyJournal() async throws {
        let double = TestHotKeyState()
        let journalURL = try #require(TemporaryDirectory.current).appending(component: "hotkeys-journal.json")
        let journal = FilePath(journalURL.path(percentEncoded: false))
        let events = Broadcast<InputEvent>()
        let (left, right, up) = (
            HotKeyBinding(id: UUID(), shortcut: SystemShortcut(keyCode: 123, modifiers: [.control])), HotKeyBinding(id: UUID(), shortcut: SystemShortcut(keyCode: 124, modifiers: [.control])),
            HotKeyBinding(id: UUID(), shortcut: SystemShortcut(keyCode: 126, modifiers: [.control]))
        )
        let registrar = HotkeyRegistrar(broadcast: events, client: double.makeClient(), journal: journal)

        try registrar.reconcile([left, right])
        expectNoDifference(double.reservedQueryCount, 1)

        try registrar.reconcile([left, right, up])
        expectNoDifference(double.reservedQueryCount, 2)

        let stream = events.stream()
        double.trigger(right.shortcut, kind: .pressed)
        double.runLoopMode = .eventTracking
        double.trigger(right.shortcut, kind: .released)
        double.runLoopMode = .default
        double.trigger(right.shortcut, kind: .released)
        let delivered = await Array(stream.prefix(2))
        expectNoDifference(delivered, [.hotKey(bindingID: right.id, shortcut: right.shortcut, kind: .pressed), .hotKey(bindingID: right.id, shortcut: right.shortcut, kind: .cancelled)])

        double.enabledSymbolic = [79, 80]
        try registrar.takeOverSymbolicHotKeys([79, 81, 79])
        try registrar.takeOverSymbolicHotKeys([79, 80])
        expectNoDifference(double.enabledSymbolic, [])
        expectNoDifference(double.symbolicUpdates.map(\.id), [79, 80])

        let journalData = try Data(contentsOf: journalURL)
        let captured = try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: journalData)
        expectNoDifference(
            captured,
            [SymbolicHotKeyJournalEntry(hotKeyID: 79, wasEnabled: true), SymbolicHotKeyJournalEntry(hotKeyID: 80, wasEnabled: true), SymbolicHotKeyJournalEntry(hotKeyID: 81, wasEnabled: false)])

        try registrar.restoreSymbolicHotKeys()
        expectNoDifference(double.enabledSymbolic, Set([79, 80]))
        expectNoDifference(try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: Data(contentsOf: journalURL)), [])

        double.enabledSymbolic = []
        double.failingSymbolic = [80]
        try journalData.write(to: journalURL)
        let relaunched = HotkeyRegistrar(broadcast: events, client: double.makeClient(), journal: journal)
        let recoveredIDs = try relaunched.restoreSymbolicHotKeys()
        expectNoDifference(recoveredIDs, [79, 81])
        expectNoDifference(double.enabledSymbolic, Set([79]))
        expectNoDifference(try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: Data(contentsOf: journalURL)), [SymbolicHotKeyJournalEntry(hotKeyID: 80, wasEnabled: true)])

        double.failingSymbolic = []
        expectNoDifference(try relaunched.restoreSymbolicHotKeys(), [80])
        expectNoDifference(double.enabledSymbolic, Set([79, 80]))
        expectNoDifference(try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: Data(contentsOf: journalURL)), [])
    }
}
