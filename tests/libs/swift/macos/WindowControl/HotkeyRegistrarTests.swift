internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreHID
internal import CustomDump
internal import Darwin
internal import Files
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
    var symbolic: [UInt32: SystemShortcut] = Dictionary(uniqueKeysWithValues: (79...81).map { id in (id, SystemShortcut(keyCode: CGKeyCode(id), modifiers: [.control])) })
    var failingSymbolic: Set<UInt32> = []
    var mapped: [HIDUsage: [HIDUsage]] = [:]
    var handlers: [SystemShortcut: @MainActor @Sendable (GlobalHotKey.Phase) -> Void] = [:]

    func makeClient() -> HotKeyClient {
        HotKeyClient(
            reservedShortcuts: { [self] in
                reservedQueryCount += 1
                return reserved
            }, runLoopMode: { [self] in runLoopMode }, symbolicHotKeys: { [self] in symbolic }, isSymbolicHotKeyEnabled: { [self] hotKeyID in enabledSymbolic.contains(hotKeyID) },
            setSymbolicHotKey: { [self] hotKeyID, enabled throws(WindowControlError) in
                switch failingSymbolic.firstIndex(of: hotKeyID) {
                case .some: throw .cancelled
                case nil: enabledSymbolic = enabled ? enabledSymbolic.union([hotKeyID]) : enabledSymbolic.subtracting([hotKeyID])
                }
            }, keyMappings: { [self] sources in mapped.filter { entry in sources.contains(entry.key) } },
            replaceKeyMappings: { [self] changes in changes.forEach { source, change in mapped[source] = change.replacement.isEmpty ? nil : change.replacement } },
            register: { [self] shortcut, handler in
                handlers[shortcut] = handler
                return Token()
            })
    }

    func trigger(_ shortcut: SystemShortcut, phase: GlobalHotKey.Phase = .pressed) { handlers[shortcut]?(phase) }
}

private func input() -> WindowSettings.Input {
    var input = WindowSettings.Input()
    input.reservedShortcutCacheTTL = .zero
    return input
}

private func bindings(_ links: BindingLink<KeyChord>...) -> BindingStore<KeyChord> { BindingStore(bindings: links) }

private func taking(_ codes: CGKeyCode...) -> BindingStore<KeyChord> {
    BindingStore(bindings: codes.map { code in BindingLink(trigger: KeyChord(.code(code), [.control]), command: .tile(.promote), allowsReservedShortcut: true) })
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct HotkeyRegistrarTests {
    @Test(
        arguments: [
            ([KeyChord(.special(.tab), [.command])], .reservedShortcut(SystemShortcut(keyCode: Key.Special.tab.codes.key, modifiers: [.command]))),
            (
                [KeyChord(.special(.space), [.control]), KeyChord(.code(Key.Special.space.codes.key), [.control])],
                .duplicateBinding(SystemShortcut(keyCode: Key.Special.space.codes.key, modifiers: [.control]))
            )
        ] as [([KeyChord], WindowControlError)]) func aRefusedSetOfBindingsLeavesTheFormerOneAtWork(chords: [KeyChord], refusal: WindowControlError) throws
    {
        let double = TestHotKeyState()
        double.reserved = [SystemShortcut(keyCode: Key.Special.tab.codes.key, modifiers: [.command])]
        let registrar = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient())
        let former = try registrar.configure(bindings: bindings(BindingLink(trigger: KeyChord(.special(.right), [.control]), command: .tile(.flatten))), input: input())
        let refused = BindingStore(bindings: chords.map { chord in BindingLink(trigger: chord, command: .tile(.promote)) })
        #expect(throws: refusal) { try registrar.configure(bindings: refused, input: input()) }
        expectNoDifference(Set(registrar.registrationAvailability.keys), Set(former.bindings.map(\.trigger)))
    }

    @Test(.timeLimit(.minutes(1))) func onlyTheBindingConfiguredLastIsAtWork() async throws {
        let double = TestHotKeyState()
        let events = Broadcast<InputEvent>()
        let registrar = HotkeyRegistrar(broadcast: events, client: double.makeClient())
        let links = [Key.Special.left, .right].map { key in BindingLink(trigger: KeyChord(.special(key), [.control]), command: .tile(.promote)) }
        let configured = try links.flatMap { link in try registrar.configure(bindings: bindings(link), input: input()).bindings }
        let stream = events.stream()
        configured.forEach { link in double.trigger(link.trigger) }
        events.finish()
        let delivered = await Array(stream)
        expectNoDifference(delivered, configured.suffix(1).map { link in InputEvent.hotKey(bindingID: link.id, shortcut: link.trigger, phase: .pressed) })
    }

    @Test(.timeLimit(.minutes(1))) func deliversPressAndReleaseOfEachRegisteredBinding() async throws {
        let double = TestHotKeyState()
        let link = BindingLink(trigger: KeyChord(.code(18), [.control]), command: .tile(.promote))
        let events = Broadcast<InputEvent>()
        let registrar = HotkeyRegistrar(broadcast: events, client: double.makeClient())
        let binding = try #require(try registrar.configure(bindings: bindings(link), input: input()).bindings.first)

        let stream = events.stream()
        double.trigger(binding.trigger, phase: .pressed)
        double.trigger(binding.trigger, phase: .released)

        events.finish()
        let delivered = await Array(stream)
        expectNoDifference(delivered, [.hotKey(bindingID: binding.id, shortcut: binding.trigger, phase: .pressed), .hotKey(bindingID: binding.id, shortcut: binding.trigger, phase: .released)])
    }

    @Test func unregisteringGivesTheKeyItsFormerMeaningAlone() throws {
        let double = TestHotKeyState()
        let (capsLock, other) = (HyperKeyPolicy.default.source, HIDUsage.keyboardOrKeypad(.keyboardF19))
        double.mapped = [capsLock: [other], other: [capsLock]]
        let registrar = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient())
        try registrar.remap(.default)
        expectNoDifference(double.mapped, [capsLock: [HyperKeyPolicy.default.destination], other: [capsLock]])
        registrar.unregisterAll()
        expectNoDifference(double.mapped, [capsLock: [other], other: [capsLock]])
    }

    @Test func aMappingLostWithItsKeyboardReturnsWithTheNextOne() throws {
        let double = TestHotKeyState()
        let registrar = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient())
        try registrar.remap(.default)
        double.mapped = [:]
        try registrar.remap(.default)
        expectNoDifference(double.mapped, [HyperKeyPolicy.default.source: [HyperKeyPolicy.default.destination]])
        registrar.unregisterAll()
        expectNoDifference(double.mapped, [:])
    }

    @Test(.temporaryFolder, arguments: [HyperKeyPolicy.default, nil]) func aStartAfterACrashGivesTheKeyItsFormerMeaning(next: HyperKeyPolicy?) throws {
        let double = TestHotKeyState()
        let journal = try FilePath(TemporaryFolder.current.url.appending(component: "overrides.json").path(percentEncoded: false))
        let crashed = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient(), journal: journal)
        try crashed.remap(.default)
        let relaunched = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient(), journal: journal)
        try relaunched.remap(next)
        relaunched.unregisterAll()
        expectNoDifference(double.mapped, [:])
        withExtendedLifetime(crashed) {}
    }

    @Test(.temporaryFolder) func aStartAfterACrashLeavesAKeyThePersonRemappedSince() throws {
        let double = TestHotKeyState()
        let journal = try FilePath(TemporaryFolder.current.url.appending(component: "overrides.json").path(percentEncoded: false))
        let crashed = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient(), journal: journal)
        try crashed.remap(.default)
        let chosen = [HyperKeyPolicy.default.source: [HIDUsage.keyboardOrKeypad(.keyboardF19)]]
        double.mapped = chosen
        let relaunched = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient(), journal: journal)
        relaunched.unregisterAll()
        expectNoDifference(double.mapped, chosen)
        withExtendedLifetime(crashed) {}
    }

    @Test func readsTheReservedShortcutsOncePerChange() throws {
        let double = TestHotKeyState()
        let registrar = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient())
        let links = [123, 124, 126].map { code in BindingLink(trigger: KeyChord(.code(code), [.control]), command: .tile(.promote)) }
        _ = try registrar.configure(bindings: BindingStore(bindings: Array(links.prefix(2))), input: input())
        expectNoDifference(double.reservedQueryCount, 1)
        _ = try registrar.configure(bindings: BindingStore(bindings: links), input: input())
        expectNoDifference(double.reservedQueryCount, 2)
    }

    @Test(.timeLimit(.minutes(1))) func aMenuThatOpensEndsAHeldShortcut() async throws {
        let double = TestHotKeyState()
        let events = Broadcast<InputEvent>()
        let registrar = HotkeyRegistrar(broadcast: events, client: double.makeClient())
        let link = BindingLink(trigger: KeyChord(.code(124), [.control]), command: .tile(.balance))
        let shortcut = try #require(try registrar.configure(bindings: bindings(link), input: input()).bindings.first).trigger
        let stream = events.stream()
        double.trigger(shortcut, phase: .pressed)
        double.runLoopMode = .eventTracking
        double.trigger(shortcut, phase: .released)
        double.runLoopMode = .default
        double.trigger(shortcut, phase: .released)
        events.finish()
        let delivered = await Array(stream)
        expectNoDifference(delivered, [.hotKey(bindingID: link.id, shortcut: shortcut, phase: .pressed), .hotKey(bindingID: link.id, shortcut: shortcut, phase: .cancelled)])
    }

    @Test func aBindingTakesTheSystemShortcutThatHoldsItsKeysWhereverItWasMoved() throws {
        let double = TestHotKeyState()
        let tab = Key.Special.tab.codes.key
        double.symbolic = [1: SystemShortcut(keyCode: tab, modifiers: [.control]), 27: SystemShortcut(keyCode: tab, modifiers: [.command])]
        double.enabledSymbolic = [1, 27]
        let registrar = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient())
        let link = BindingLink(trigger: KeyChord(.special(.tab), [.command]), command: .switcher(.open(slot: 1)), allowsReservedShortcut: true)
        _ = try registrar.configure(bindings: bindings(link), input: input())
        expectNoDifference(double.enabledSymbolic, [1])
        _ = try registrar.configure(bindings: bindings(), input: input())
        expectNoDifference(double.enabledSymbolic, [1, 27])
    }

    @Test(.temporaryFolder) func aShortcutThePersonTurnedOffAfterARestartStaysOff() throws {
        let double = TestHotKeyState()
        let journal = try FilePath(TemporaryFolder.current.url.appending(component: "overrides.json").path(percentEncoded: false))
        let crashed = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient(), journal: journal, boot: UUID())
        _ = try crashed.configure(bindings: taking(79), input: input())
        let restarted = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient(), journal: journal, boot: UUID())
        expectNoDifference(restarted.restoreSymbolicHotKeys().restored, [])
        expectNoDifference(double.enabledSymbolic, [])
        withExtendedLifetime(crashed) {}
    }

    @Test(.temporaryFolder, .timeLimit(.minutes(1)), arguments: [false, true]) func aKilledProcessStartsItsRecoveryUnlessItGaveEverythingBack(gaveBack: Bool) async throws {
        let folder = try TemporaryFolder.current.url.path(percentEncoded: false)
        _ = try fileCall { unsafe FilePath(folder).appending("recovered").withPlatformString { path in unsafe mkfifo(path, S_IRUSR | S_IWUSR) } }
        let reading = OwnedFileDescriptor(try FileDescriptor.open(FilePath(folder).appending("recovered"), .readWrite))
        await #expect(processExitsWith: .signal(SIGKILL)) { [folder = folder as String, gaveBack] in
            try await MainActor.run {
                let registrar = HotkeyRegistrar(
                    broadcast: Broadcast(), client: TestHotKeyState().makeClient(), journal: FilePath(folder).appending("overrides.json"),
                    recovery: ("/bin/sh", ["-c", #"echo ran > "$0""#, folder + "/recovered"]))
                try registrar.remap(.default)
                _ = gaveBack ? registrar.unregisterAll() : nil
                withExtendedLifetime(registrar) { _ = kill(getpid(), SIGKILL) }
            }
        }
        let chunks = reading.descriptor.chunks()
        let written = await Task.withDeadline(in: .seconds(gaveBack ? 1 : 10)) { await chunks.results().first { _ in true } }
        expectNoDifference(written != nil, !gaveBack)
    }

    @Test(.temporaryFolder) func aStartAfterACrashGivesSystemShortcutsTheirFormerState() throws {
        let double = TestHotKeyState()
        double.enabledSymbolic = [79, 80]
        let journal = try FilePath(TemporaryFolder.current.url.appending(component: "overrides.json").path(percentEncoded: false))
        let crashed = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient(), journal: journal)
        _ = try crashed.configure(bindings: taking(79), input: input())
        _ = try crashed.configure(bindings: taking(79, 80, 81), input: input())
        try #require(double.enabledSymbolic == [])
        HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient(), journal: journal).restoreSymbolicHotKeys()
        expectNoDifference(double.enabledSymbolic, [79, 80])
        withExtendedLifetime(crashed) {}
    }

    @Test func aSystemShortcutThatRefusesWaitsForTheNextTry() throws {
        let double = TestHotKeyState()
        double.enabledSymbolic = [79, 80]
        let registrar = HotkeyRegistrar(broadcast: Broadcast(), client: double.makeClient())
        _ = try registrar.configure(bindings: taking(79, 80), input: input())
        let restored = ([[80], []] as [Set<UInt32>]).map { failing in
            double.failingSymbolic = failing
            return registrar.restoreSymbolicHotKeys().restored
        }
        expectNoDifference(restored, [[79], [80]])
    }
}
