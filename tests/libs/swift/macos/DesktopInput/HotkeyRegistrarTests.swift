import CustomDump
import Foundation
import KeyLayout
import Synchronization
import Testing

@testable import DesktopInput

// --- [DOUBLES] -------------------------------------------------------------------------

@MainActor
private final class TestHotKeyState {
    private final class Token {}

    var reserved: Set<SystemShortcut> = []
    var reservedQueryCount = 0
    var secureInput = false
    var suspendedCalls: [Bool] = []
    var enabledSymbolic: Set<UInt32> = [79]
    var symbolicUpdates: [(id: UInt32, enabled: Bool)] = []
    var handlers: [SystemShortcut: @MainActor @Sendable (GlobalHotKeyEventKind) -> Void] = [:]

    func makeClient() -> HotKeyClient {
        HotKeyClient(
            reservedShortcuts: { [self] () throws(KeyLayoutError) -> Set<SystemShortcut> in
                reservedQueryCount += 1
                return reserved
            },
            isSecureInputActive: { [self] in secureInput },
            setSuspended: { [self] suspended in suspendedCalls.append(suspended) },
            isSymbolicHotKeyEnabled: { [self] hotKeyID in enabledSymbolic.contains(hotKeyID) },
            setSymbolicHotKey: { [self] hotKeyID, enabled in
                symbolicUpdates.append((hotKeyID, enabled))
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

        #expect(throws: DesktopInputError(subject: "binding reserved", reason: .reservedShortcut(reservedShortcut))) {
            try registrar.register(HotKeyBinding(id: "reserved", shortcut: reservedShortcut))
        }

        try registrar.register(HotKeyBinding(id: "left", shortcut: tileLeft))
        #expect(throws: DesktopInputError(subject: "binding left", reason: .duplicateBinding(tileLeft))) {
            try registrar.register(HotKeyBinding(id: "left-dup", shortcut: tileLeft))
        }

        try registrar.reconcile([HotKeyBinding(id: "right", shortcut: tileRight)])
        expectNoDifference(registrar.registeredBindings.map(\.id), ["right"])
    }

    @Test
    func suppressesHotKeysDuringSecureInputAndEmitsStreamEventsWhenActive() async throws {
        let double = TestHotKeyState()
        let shortcut = SystemShortcut(keyCode: 18, modifiers: [.control])
        let registrar = HotkeyRegistrar(client: double.makeClient())
        try registrar.register(HotKeyBinding(id: "space-1", shortcut: shortcut))

        let collected = Mutex<[InputEvent]>([])
        let stream = registrar.events()
        let consumer = Task { @MainActor in
            for await event in stream {
                collected.withLock { items in items.append(event) }
                if collected.withLock({ items in items.count }) == 2 {
                    break
                }
            }
        }

        await Task.yield()
        double.secureInput = true
        double.trigger(shortcut, kind: .pressed)
        double.secureInput = false
        double.trigger(shortcut, kind: .pressed)
        await consumer.value

        expectNoDifference(
            collected.withLock { $0 },
            [
                .secureInputChanged(enabled: true),
                .hotKey(bindingID: "space-1", event: GlobalHotKeyEvent(shortcut: shortcut, kind: .pressed)),
            ],
        )
    }

    @Test
    func cachesReservedShortcutsSuppressesMenuTrackingAndRecoversSymbolicHotKeyJournal() async throws {
        let double = TestHotKeyState()
        let currentNow = Mutex<Duration>(.seconds(100))
        let menuOpen = Mutex(false)
        let registrar = HotkeyRegistrar(
            client: double.makeClient(),
            reservedCacheTTL: .seconds(30),
            clockNow: { currentNow.withLock { $0 } },
            isMenuTrackingActive: { menuOpen.withLock { $0 } },
        )

        try registrar.register(HotKeyBinding(id: "left", shortcut: SystemShortcut(keyCode: 123, modifiers: [.control])))
        try registrar.register(HotKeyBinding(id: "right", shortcut: SystemShortcut(keyCode: 124, modifiers: [.control])))
        expectNoDifference(double.reservedQueryCount, 1)

        currentNow.withLock { value in value += .seconds(31) }
        try registrar.register(HotKeyBinding(id: "up", shortcut: SystemShortcut(keyCode: 126, modifiers: [.control])))
        expectNoDifference(double.reservedQueryCount, 2)

        let events = Mutex<[InputEvent]>([])
        let stream = registrar.events()
        let reader = Task { @MainActor in
            for await event in stream {
                events.withLock { list in list.append(event) }
                if events.withLock(\.count) == 1 {
                    break
                }
            }
        }
        await Task.yield()

        let rightShortcut = SystemShortcut(keyCode: 124, modifiers: [.control])
        menuOpen.withLock { value in value = true }
        double.trigger(rightShortcut, kind: .pressed)
        menuOpen.withLock { value in value = false }
        double.trigger(rightShortcut, kind: .pressed)
        await reader.value
        expectNoDifference(events.withLock(\.count), 1)

        let journalDir = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: journalDir) }
        let journalURL = journalDir.appending(component: "symbolic.json")

        try registrar.takeOverSymbolicHotKeys([79, 81], journalURL: journalURL)
        expectNoDifference(double.enabledSymbolic.contains(79), false)

        let relaunched = HotkeyRegistrar(client: double.makeClient())
        let recoveredIDs = try relaunched.recoverPendingSymbolicHotKeyJournal(from: journalURL)
        expectNoDifference(recoveredIDs, [79, 81])
        expectNoDifference(double.enabledSymbolic.contains(79), true)
    }
}
