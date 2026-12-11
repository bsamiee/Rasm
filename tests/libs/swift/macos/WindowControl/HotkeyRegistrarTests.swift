internal import AsyncAlgorithms
internal import CustomDump
internal import Errors
internal import Foundation
internal import KeyLayout
internal import Synchronization
internal import System
internal import Testing

@testable internal import WindowControl

// --- [DOUBLES] -------------------------------------------------------------------------

@MainActor
private final class TestHotKeyState {
    private final class Token {}

    var reserved: Set<SystemShortcut> = []
    var reservedQueryCount = 0
    var secureInput = false
    var suspendedCalls: [Bool] = []
    var enabledSymbolic: Set<UInt32> = [79]
    var failingSymbolic: Set<UInt32> = []
    var symbolicUpdates: [(id: UInt32, enabled: Bool)] = []
    var handlers: [SystemShortcut: @MainActor @Sendable (GlobalHotKeyEventKind) -> Void] = [:]

    func makeClient() -> HotKeyClient {
        HotKeyClient(
            reservedShortcuts: { [self] () throws(DomainError<KeyLayoutReason>) -> Set<SystemShortcut> in
                reservedQueryCount += 1
                return reserved
            },
            isSecureInputActive: { [self] in secureInput },
            setSuspended: { [self] suspended in suspendedCalls.append(suspended) },
            isSymbolicHotKeyEnabled: { [self] hotKeyID in enabledSymbolic.contains(hotKeyID) },
            setSymbolicHotKey: { [self] hotKeyID, enabled in
                symbolicUpdates.append((hotKeyID, enabled))
                guard !failingSymbolic.contains(hotKeyID) else { return false }
                if enabled {
                    enabledSymbolic.insert(hotKeyID)
                } else {
                    enabledSymbolic.remove(hotKeyID)
                }
                return true
            },
            register: { [self] shortcut, handler in
                handlers[shortcut] = handler
                return Token()
            },
        )
    }

    func trigger(_ shortcut: SystemShortcut, kind: GlobalHotKeyEventKind = .pressed) {
        handlers[shortcut]?(kind)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite
@MainActor
struct HotkeyRegistrarTests {
    @Test
    func rejectsReservedAndDuplicateShortcutsAndReconcilesConfigChanges() throws {
        let double = TestHotKeyState()
        let reservedShortcut = SystemShortcut(keyCode: 48, modifiers: [.command])
        let tileLeft = SystemShortcut(keyCode: 123, modifiers: [.control, .option])
        let tileRight = SystemShortcut(keyCode: 124, modifiers: [.control, .option])
        double.reserved = [reservedShortcut]

        let registrar = HotkeyRegistrar(client: double.makeClient())

        #expect(throws: DomainError<DesktopInputReason>(subject: "binding reserved", reason: .reservedShortcut(reservedShortcut))) {
            try registrar.register(HotKeyBinding(id: "reserved", shortcut: reservedShortcut))
        }

        try registrar.register(HotKeyBinding(id: "left", shortcut: tileLeft))
        #expect(throws: DomainError<DesktopInputReason>(subject: "binding left", reason: .duplicateBinding(tileLeft))) {
            try registrar.register(HotKeyBinding(id: "left-dup", shortcut: tileLeft))
        }

        try registrar.reconcile([HotKeyBinding(id: "right", shortcut: tileRight)])
        expectNoDifference(registrar.registeredBindings.map(\.id), ["right"])
    }

    @Test(.timeLimit(.minutes(1)))
    func deliversRegisteredHotKeysDuringSecureInputAndReportsStateChanges() async throws {
        let double = TestHotKeyState()
        let shortcut = SystemShortcut(keyCode: 18, modifiers: [.control])
        let registrar = HotkeyRegistrar(client: double.makeClient())
        try registrar.register(HotKeyBinding(id: "space-1", shortcut: shortcut))

        let stream = registrar.events()
        double.secureInput = true
        double.trigger(shortcut, kind: .pressed)
        double.trigger(shortcut, kind: .released)
        double.secureInput = false
        double.trigger(shortcut, kind: .pressed)

        let collected = await Array(stream.prefix(5))

        expectNoDifference(
            collected,
            [
                .secureInputChanged(enabled: true),
                .hotKey(bindingID: "space-1", event: GlobalHotKeyEvent(shortcut: shortcut, kind: .pressed)),
                .hotKey(bindingID: "space-1", event: GlobalHotKeyEvent(shortcut: shortcut, kind: .released)),
                .secureInputChanged(enabled: false),
                .hotKey(bindingID: "space-1", event: GlobalHotKeyEvent(shortcut: shortcut, kind: .pressed)),
            ],
        )
    }

    @Test(.timeLimit(.minutes(1)))
    func cachesReservedShortcutsSuppressesMenuTrackingAndRecoversSymbolicHotKeyJournal() async throws {
        let double = TestHotKeyState()
        let journalDir = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: journalDir)
            } catch {
                Issue.record(error)
            }
        }
        let stateDirectory = FilePath(journalDir.path(percentEncoded: false))
        let journalURL = journalDir.appending(component: "hotkeys-journal.json")
        let currentNow = Mutex<Duration>(.seconds(100))
        let menuOpen = Mutex(false)
        let registrar = HotkeyRegistrar(
            client: double.makeClient(),
            stateDirectory: stateDirectory,
            policy: HotkeyPolicy(reservedCacheTTL: .seconds(30)),
            clockNow: { currentNow.withLock { $0 } },
            isMenuTrackingActive: { menuOpen.withLock { $0 } },
        )

        try registrar.register(HotKeyBinding(id: "left", shortcut: SystemShortcut(keyCode: 123, modifiers: [.control])))
        try registrar.register(HotKeyBinding(id: "right", shortcut: SystemShortcut(keyCode: 124, modifiers: [.control])))
        expectNoDifference(double.reservedQueryCount, 1)

        currentNow.withLock { value in value += .seconds(31) }
        try registrar.register(HotKeyBinding(id: "up", shortcut: SystemShortcut(keyCode: 126, modifiers: [.control])))
        expectNoDifference(double.reservedQueryCount, 2)

        let stream = registrar.events()
        let rightShortcut = SystemShortcut(keyCode: 124, modifiers: [.control])
        menuOpen.withLock { value in value = true }
        double.trigger(rightShortcut, kind: .pressed)
        menuOpen.withLock { value in value = false }
        double.trigger(rightShortcut, kind: .released)
        let events = await Array(stream.prefix(1))
        expectNoDifference(
            events,
            [.hotKey(bindingID: "right", event: GlobalHotKeyEvent(shortcut: rightShortcut, kind: .released))],
        )

        double.enabledSymbolic = [79, 80]
        try registrar.takeOverSymbolicHotKeys([79, 81, 79])
        try registrar.takeOverSymbolicHotKeys([79, 80])
        expectNoDifference(double.enabledSymbolic, [])
        expectNoDifference(double.symbolicUpdates.map(\.id), [79, 80])

        let journalData = try Data(contentsOf: journalURL)
        let captured = try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: journalData)
        expectNoDifference(
            captured,
            [
                SymbolicHotKeyJournalEntry(hotKeyID: 79, wasEnabled: true),
                SymbolicHotKeyJournalEntry(hotKeyID: 80, wasEnabled: true),
                SymbolicHotKeyJournalEntry(hotKeyID: 81, wasEnabled: false),
            ],
        )

        try registrar.restoreSymbolicHotKeys()
        expectNoDifference(double.enabledSymbolic, Set([79, 80]))
        expectNoDifference(
            try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: Data(contentsOf: journalURL)),
            [],
        )

        double.enabledSymbolic = []
        double.failingSymbolic = [80]
        try journalData.write(to: journalURL)
        let relaunched = HotkeyRegistrar(client: double.makeClient(), stateDirectory: stateDirectory)
        let recoveredIDs = try relaunched.recoverPendingSymbolicHotKeyJournal()
        expectNoDifference(recoveredIDs, [79, 81])
        expectNoDifference(double.enabledSymbolic, Set([79]))
        expectNoDifference(
            try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: Data(contentsOf: journalURL)),
            [SymbolicHotKeyJournalEntry(hotKeyID: 80, wasEnabled: true)],
        )

        double.failingSymbolic = []
        expectNoDifference(try relaunched.recoverPendingSymbolicHotKeyJournal(), [80])
        expectNoDifference(double.enabledSymbolic, Set([79, 80]))
        expectNoDifference(
            try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: Data(contentsOf: journalURL)),
            [],
        )
    }
}
