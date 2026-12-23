internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Keyboard
internal import System
internal import TestSupport
internal import Testing

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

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
            reservedShortcuts: { [self] in
                reservedQueryCount += 1
                return reserved
            }, runLoopMode: { [self] in runLoopMode }, isSymbolicHotKeyEnabled: { [self] hotKeyID in enabledSymbolic.contains(hotKeyID) },
            setSymbolicHotKey: { [self] hotKeyID, enabled throws(WindowControlError) in
                symbolicUpdates.append((hotKeyID, enabled))
                switch failingSymbolic.firstIndex(of: hotKeyID) {
                case .some: throw .init(.cancelled)
                case nil: enabledSymbolic = enabled ? enabledSymbolic.union([hotKeyID]) : enabledSymbolic.subtracting([hotKeyID])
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

private func input(symbolicHotKeys: Set<UInt32> = []) -> WindowSettings.Input {
    var input = WindowSettings.Input()
    input.reservedShortcutCacheTTL = .zero
    input.symbolicHotKeys = symbolicHotKeys
    return input
}

private func bindings(_ links: BindingLink<KeyChord>...) -> BindingStore<KeyChord> { BindingStore(bindings: links) }

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct HotkeyRegistrarTests {
    @Test func rejectsReservedAndDuplicateShortcutsAndReconcilesConfigChanges() throws {
        let double = TestHotKeyState()
        let (reserved, left, duplicate, right) = (
            BindingLink(trigger: KeyChord(.special(.tab), [.command]), command: .tilePromote), BindingLink(trigger: KeyChord(.special(.space), [.control, .option]), command: .tilePromote),
            BindingLink(trigger: KeyChord(.code(Key.Special.space.codes.key), [.control, .option]), command: .tileBalance),
            BindingLink(trigger: KeyChord(.special(.right), [.control, .option]), command: .tileFlatten)
        )
        let (reservedShortcut, leftShortcut, rightShortcut) = try (reserved.trigger.shortcut(), left.trigger.shortcut(), right.trigger.shortcut())
        double.reserved = [reservedShortcut]

        let registrar = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient())

        let reservedFailure = #expect(throws: WindowControlError.self) { try registrar.configure(bindings: bindings(reserved), input: input()) }
        expectNoDifference(reservedFailure?.reason[case: \.reservedShortcut], reservedShortcut)

        _ = try registrar.configure(bindings: bindings(left), input: input())
        let duplicateFailure = #expect(throws: WindowControlError.self) { try registrar.configure(bindings: bindings(left, duplicate), input: input()) }
        expectNoDifference(duplicateFailure?.reason[case: \.duplicateBinding], leftShortcut)

        _ = try registrar.configure(bindings: bindings(right), input: input())
        expectNoDifference(Set(registrar.registrationAvailability.keys), [rightShortcut])
    }

    @Test(.timeLimit(.minutes(1))) func deliversPressAndReleaseOfEachRegisteredBinding() async throws {
        let double = TestHotKeyState()
        let link = BindingLink(trigger: KeyChord(.code(18), [.control]), command: .tilePromote)
        let events = Broadcast<InputEvent>()
        let registrar = HotkeyRegistrar(broadcast: events, client: double.makeClient())
        let binding = try #require(try registrar.configure(bindings: bindings(link), input: input()).bindings.first)

        let stream = events.stream()
        double.trigger(binding.trigger, kind: .pressed)
        double.trigger(binding.trigger, kind: .released)

        let delivered = await Array(stream.prefix(2))
        expectNoDifference(delivered, [.hotKey(bindingID: binding.id, shortcut: binding.trigger, kind: .pressed), .hotKey(bindingID: binding.id, shortcut: binding.trigger, kind: .released)])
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
            BindingLink(trigger: KeyChord(.code(123), [.control]), command: .tilePromote), BindingLink(trigger: KeyChord(.code(124), [.control]), command: .tileBalance),
            BindingLink(trigger: KeyChord(.code(126), [.control]), command: .tileFlatten)
        )
        let registrar = HotkeyRegistrar(broadcast: events, client: double.makeClient(), journal: journal)

        _ = try registrar.configure(bindings: bindings(left, right), input: input())
        expectNoDifference(double.reservedQueryCount, 1)

        let registered = try registrar.configure(bindings: bindings(left, right, up), input: input())
        expectNoDifference(double.reservedQueryCount, 2)

        let shortcut = try #require(registered.bindings.first { link in link.id == right.id }).trigger
        let stream = events.stream()
        double.trigger(shortcut, kind: .pressed)
        double.runLoopMode = .eventTracking
        double.trigger(shortcut, kind: .released)
        double.runLoopMode = .default
        double.trigger(shortcut, kind: .released)
        let delivered = await Array(stream.prefix(2))
        expectNoDifference(delivered, [.hotKey(bindingID: right.id, shortcut: shortcut, kind: .pressed), .hotKey(bindingID: right.id, shortcut: shortcut, kind: .cancelled)])

        double.enabledSymbolic = [79, 80]
        _ = try registrar.configure(bindings: bindings(left, right, up), input: input(symbolicHotKeys: [79, 81]))
        _ = try registrar.configure(bindings: bindings(left, right, up), input: input(symbolicHotKeys: [79, 80, 81]))
        expectNoDifference(double.enabledSymbolic, [])
        expectNoDifference(double.symbolicUpdates.map(\.id), [79, 80])

        let journalData = try Data(contentsOf: journalURL)
        let captured = try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: journalData)
        expectNoDifference(
            captured,
            [SymbolicHotKeyJournalEntry(hotKeyID: 79, wasEnabled: true), SymbolicHotKeyJournalEntry(hotKeyID: 80, wasEnabled: true), SymbolicHotKeyJournalEntry(hotKeyID: 81, wasEnabled: false)])

        registrar.restoreSymbolicHotKeys()
        expectNoDifference(double.enabledSymbolic, Set([79, 80]))
        expectNoDifference(try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: Data(contentsOf: journalURL)), [])

        double.enabledSymbolic = []
        double.failingSymbolic = [80]
        try journalData.write(to: journalURL)
        let relaunched = HotkeyRegistrar(broadcast: events, client: double.makeClient(), journal: journal)
        let recovered = relaunched.restoreSymbolicHotKeys()
        expectNoDifference(recovered.restored, [79, 81])
        expectNoDifference(recovered.failures, [WindowControlError(.cancelled)])
        expectNoDifference(double.enabledSymbolic, Set([79]))
        expectNoDifference(try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: Data(contentsOf: journalURL)), [SymbolicHotKeyJournalEntry(hotKeyID: 80, wasEnabled: true)])

        double.failingSymbolic = []
        expectNoDifference(relaunched.restoreSymbolicHotKeys().restored, [80])
        expectNoDifference(double.enabledSymbolic, Set([79, 80]))
        expectNoDifference(try JSONDecoder().decode([SymbolicHotKeyJournalEntry].self, from: Data(contentsOf: journalURL)), [])
    }
}
