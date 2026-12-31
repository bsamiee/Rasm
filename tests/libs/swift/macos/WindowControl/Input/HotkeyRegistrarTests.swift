internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import CoreHID
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Foundation
internal import Keyboard
internal import Pointer
internal import System
internal import Tagged
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor private final class HotKeyDouble {
    let events = Broadcast<InputEvent>()
    var reserved: Set<SystemShortcut> = []
    var reservedReads = 0
    var runLoopMode = RunLoop.Mode.default
    var enabled: Set<UInt32> = [79]

    var assigned: Result<[UInt32: SystemShortcut], WindowControlError> = .success(
        Dictionary(uniqueKeysWithValues: ([79, 80, 81] as [UInt32]).map { id in (id, SystemShortcut(keyCode: CGKeyCode(id), modifiers: [.control])) }))

    var stuck: Set<UInt32> = []
    var mapped: [HIDUsage: [HIDUsage]]? = [:]
    var write = HotkeyRegistrarTests.Write.accepted
    var active: [SystemShortcut: (id: UUID, handler: @MainActor @Sendable (GlobalHotKey.Phase) -> Void)] = [:]
    var registrations = 0
    var cancelled: Set<UUID> = []

    private var client: HotKeyClient {
        HotKeyClient(
            reservedShortcuts: { [self] in
                reservedReads += 1
                return reserved
            }, runLoopMode: { [self] in runLoopMode }, symbolicHotKeys: { [self] () throws(WindowControlError) in try assigned.get() }, isSymbolicHotKeyEnabled: { [self] id in enabled.contains(id) },
            setSymbolicHotKey: { [self] id, isEnabled throws(WindowControlError) in
                try WindowControlError.require(!stuck.contains(id), .cancelled)
                enabled = isEnabled ? enabled.union([id]) : enabled.subtracting([id])
            }, keyMappings: { [self] sources in mapped?.filter { entry in sources.contains(entry.key) } },
            replaceKeyMappings: { [self] changes, _, beforeWrite throws(KeyboardError) in
                let previous = mapped ?? [:]
                try beforeWrite()
                try KeyboardError.require(write != .refused, .mappingRefused)
                mapped = previous.merging(changes.mapValues(\.replacement)) { _, next in next }.filter { _, destinations in !destinations.isEmpty }
                try KeyboardError.require(write != .unread, .mappingReadback(previous: previous, cause: .mappingUnavailable))
            },
            register: { [self] shortcut, handler in
                let id = UUID()
                registrations += 1
                active[shortcut] = (id, handler)
                return (
                    availability: { [self] in cancelled.contains(id) ? .cancelled : .registered },
                    cancel: { [self] in
                        cancelled.insert(id)
                        active[shortcut] = active[shortcut]?.id == id ? nil : active[shortcut]
                    }
                )
            })
    }

    func registrar(journal: FilePath? = nil, recovery: (executable: FilePath, arguments: [String])? = nil, boot: UUID = DesktopFixtures.primaryUUID) -> HotkeyRegistrar {
        HotkeyRegistrar(broadcast: events, client: client, journal: journal, recovery: recovery, boot: boot)
    }

    func trigger(_ shortcut: SystemShortcut, _ phase: GlobalHotKey.Phase = .pressed) { active[shortcut]?.handler(phase) }

    func delivered(during work: () throws -> Void) async rethrows -> [InputEvent] {
        let stream = events.stream()
        try work()
        events.finish()
        return await Array(stream).filter { event in event != .hotKeyAvailabilityChanged }
    }
}

extension HotkeyRegistrar {
    @discardableResult fileprivate func configure(_ links: BindingLink<KeyChord>..., layouts: [KeyboardLayout]? = nil) throws(WindowControlError) -> [BindingLink<SystemShortcut>] {
        try configure(bindings: BindingStore(bindings: links), layouts: layouts)
    }

    @discardableResult fileprivate func configure(bindings: BindingStore<KeyChord>, layouts: [KeyboardLayout]? = nil) throws(WindowControlError) -> [BindingLink<SystemShortcut>] {
        var input = WindowSettings.Input()
        (input.hyperKey, input.reservedShortcutCacheTTL) = (nil, .zero)
        return try configure(bindings: bindings, input: input, layouts: layouts).bindings
    }

    fileprivate func take(_ codes: CGKeyCode...) throws(WindowControlError) {
        try configure(bindings: BindingStore(bindings: codes.map { code in BindingLink(trigger: KeyChord(.code(code), [.control]), command: .tile(.flatten), allowsReservedShortcut: true) }))
    }
}

private func link(_ key: Key, _ command: WindowCommand = .tile(.flatten), id: UUID = UUID()) -> BindingLink<KeyChord> { BindingLink(trigger: KeyChord(key, [.control]), command: command, id: id) }

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct HotkeyRegistrarTests {
    enum Write { case accepted, refused, unread }

    private nonisolated static let (capsLock, escape, f19) = (HyperKeyPolicy.default.source, HIDUsage.keyboardOrKeypad(.keyboardEscape), HIDUsage.keyboardOrKeypad(.keyboardF19))

    private let double = HotKeyDouble()
    private let journal: FilePath

    init() throws { journal = try TemporaryFolder.current.path.appending("overrides.json") }

    // --- [BINDINGS]

    @Test(
        arguments: [
            ([KeyChord(.special(.tab), [.command])], .reservedShortcut(SystemShortcut(keyCode: Key.Special.tab.codes.key, modifiers: [.command]))),
            (
                [KeyChord(.special(.space), [.control]), KeyChord(.code(Key.Special.space.codes.key), [.control])],
                .duplicateBinding(SystemShortcut(keyCode: Key.Special.space.codes.key, modifiers: [.control]))
            )
        ] as [([KeyChord], WindowControlError)]) func aRefusedSetOfBindingsLeavesTheFormerOneAtWork(chords: [KeyChord], refusal: WindowControlError) throws
    {
        double.reserved = [SystemShortcut(keyCode: Key.Special.tab.codes.key, modifiers: [.command])]
        let registrar = double.registrar()
        let former = try registrar.configure(link(.special(.right)))
        #expect(throws: refusal) { try registrar.configure(bindings: BindingStore(bindings: chords.map { chord in BindingLink(trigger: chord, command: .tile(.promote)) })) }
        expectNoDifference(Array(registrar.registrationAvailability.keys), former.map(\.trigger))
    }

    @Test func onlyTheBindingConfiguredLastIsAtWork() async throws {
        let registrar = double.registrar()
        let configured = try [Key.Special.left, .right].flatMap { key in try registrar.configure(link(.special(key))) }
        let delivered = await double.delivered { configured.forEach { link in double.trigger(link.trigger) } }
        expectNoDifference(delivered, configured.suffix(1).map { link in InputEvent.hotKey(link, phase: .pressed) })
    }

    @Test(
        arguments: [
            ([(false, .pressed), (false, .released)], [.pressed, .released]), ([(false, .pressed), (true, .released), (false, .released)], [.pressed, .cancelled]),
            ([(true, .pressed), (false, .released)], [])
        ] as [([(Bool, GlobalHotKey.Phase)], [GlobalHotKey.Phase])]) func aHeldShortcutEndsWithItsKeyOrWithAMenuThatOpens(
            presses: [(Bool, GlobalHotKey.Phase)], phases: [GlobalHotKey.Phase]
        ) async throws
    {
        let registrar = double.registrar()
        let binding = try #require(try registrar.configure(link(.code(18))).first)
        let delivered = await double.delivered {
            presses.forEach { isTracking, phase in
                double.runLoopMode = isTracking ? .eventTracking : .default
                double.trigger(binding.trigger, phase)
            }
        }
        expectNoDifference(delivered, phases.map { phase in InputEvent.hotKey(binding, phase: phase) })
        withExtendedLifetime(registrar) {}
    }

    @Test func aHeldShortcutEndsAsTheCommandItBeganWhenItsCommandChanges() async throws {
        let registrar = double.registrar()
        let (id, key) = (UUID(), Key.code(18))
        let former = try #require(try registrar.configure(link(key, .tile(.balance), id: id)).first)
        let delivered = try await double.delivered {
            double.trigger(former.trigger)
            try registrar.configure(link(key, .tile(.flatten), id: id))
            double.trigger(former.trigger, .released)
        }
        expectNoDifference(delivered, [.hotKey(former, phase: .pressed), .hotKey(former, phase: .cancelled)])
    }

    @Test func aFailedLayoutReadKeepsTheKeysThatFollowNoLayout() throws {
        let (id, registrar) = (UUID(), double.registrar())
        let declared = BindingStore(bindings: [link(.code(18), id: id), link(.character("q"), id: id)])
        let configured = try registrar.configure(bindings: declared, layouts: KeyboardLayout.layouts())
        try #require(configured.count == 2)
        let retained = registrar.retainPhysicalBindings(BindingStore(bindings: configured), declared: declared)
        expectNoDifference(retained.bindings.map(\.trigger), [SystemShortcut(keyCode: 18, modifiers: [.control])])
        expectNoDifference(Array(double.active.keys), retained.bindings.map(\.trigger))
    }

    @Test func theReservedShortcutsAreReadOncePerChange() throws {
        let registrar = double.registrar()
        let links = ([123, 124, 126] as [CGKeyCode]).map { code in link(.code(code)) }
        let reads = try [2, 3].map { count in
            try registrar.configure(bindings: BindingStore(bindings: Array(links.prefix(count))))
            return double.reservedReads
        }
        expectNoDifference(reads, [1, 2])
    }

    // --- [KEY_MAPPINGS]

    @Test func unregisteringGivesTheKeyItsFormerMeaningAlone() throws {
        double.mapped = [Self.capsLock: [Self.f19], Self.f19: [Self.capsLock]]
        let registrar = double.registrar()
        try registrar.remap(.default)
        expectNoDifference(double.mapped, [Self.capsLock: [HyperKeyPolicy.default.destination], Self.f19: [Self.capsLock]])
        registrar.unregisterAll()
        expectNoDifference(double.mapped, [Self.capsLock: [Self.f19], Self.f19: [Self.capsLock]])
    }

    @Test func aMappingLostWithItsKeyboardReturnsWithTheNextOne() throws {
        double.mapped = nil
        let registrar = double.registrar()
        try registrar.remap(.default)
        try registrar.setKeyboardServicePresent(false)
        double.mapped = nil
        try registrar.setKeyboardServicePresent(true)
        try registrar.remap(.default)
        expectNoDifference(double.mapped, [Self.capsLock: [HyperKeyPolicy.default.destination]])
        double.mapped = nil
        #expect(throws: WindowControlError.keyLayout(.mappingUnavailable)) { try registrar.remap(.default) }
    }

    @Test func aMappingThePersonDeletedStaysDeletedUntilThePolicyChanges() throws {
        let registrar = double.registrar()
        try registrar.remap(.default)
        double.mapped = [:]
        try registrar.setKeyboardServicePresent(true)
        try registrar.remap(.default)
        expectNoDifference(double.mapped, [:])
        try registrar.remap(nil)
        try registrar.remap(.default)
        expectNoDifference(double.mapped, [Self.capsLock: [HyperKeyPolicy.default.destination]])
    }

    @Test(arguments: [HyperKeyPolicy.default, nil]) func aStartAfterACrashGivesTheKeyItsFormerMeaning(next: HyperKeyPolicy?) throws {
        let crashed = double.registrar(journal: journal)
        try crashed.remap(.default)
        let relaunched = double.registrar(journal: journal)
        try relaunched.remap(next)
        relaunched.unregisterAll()
        expectNoDifference(double.mapped, [:])
        withExtendedLifetime(crashed) {}
    }

    @Test(
        arguments: [
            (.refused, .mappingRefused, HyperKeyPolicy.default.destination),
            (.unread, .mappingReadback(previous: [Self.capsLock: [HyperKeyPolicy.default.destination]], cause: .mappingUnavailable), Self.f19)
        ] as [(Write, KeyboardError, HIDUsage)]) func aStartAfterAFailedChangeGivesTheKeyBackFromWhateverItWasLeftAs(write: Write, refusal: KeyboardError, standing: HIDUsage) throws
    {
        double.mapped = [Self.capsLock: [Self.escape]]
        let crashed = double.registrar(journal: journal)
        try crashed.remap(.default)
        double.write = write
        #expect(throws: WindowControlError.keyLayout(refusal)) { try crashed.remap(HyperKeyPolicy(source: Self.capsLock, destination: Self.f19)) }
        expectNoDifference(double.mapped, [Self.capsLock: [standing]])
        double.write = .accepted
        double.registrar(journal: journal).unregisterAll()
        expectNoDifference(double.mapped, [Self.capsLock: [Self.escape]])
        withExtendedLifetime(crashed) {}
    }

    @Test func aStartAfterACrashLeavesAKeyThePersonRemappedSince() throws {
        let crashed = double.registrar(journal: journal)
        try crashed.remap(.default)
        double.mapped = [Self.capsLock: [Self.f19]]
        double.registrar(journal: journal).unregisterAll()
        expectNoDifference(double.mapped, [Self.capsLock: [Self.f19]])
        withExtendedLifetime(crashed) {}
    }

    // --- [SYSTEM_SHORTCUTS]

    @Test func aBindingTakesEachSystemShortcutThatHoldsItsKeysAndGivesBackWhatWasOn() throws {
        let tab = Key.Special.tab.codes.key
        double.assigned = .success([
            1: SystemShortcut(keyCode: tab, modifiers: [.control]), 27: SystemShortcut(keyCode: tab, modifiers: [.command]), 28: SystemShortcut(keyCode: tab, modifiers: [.command])
        ])
        double.enabled = [1, 27]
        let registrar = double.registrar()
        try registrar.configure(BindingLink(trigger: KeyChord(.special(.tab), [.command]), command: .switcher(.open(slot: 1)), allowsReservedShortcut: true))
        expectNoDifference(double.enabled, [1])
        try registrar.configure()
        expectNoDifference(double.enabled, [1, 27])
    }

    @Test func bindingsStayAsTheyWereWhenTheSystemShortcutsCannotBeRead() throws {
        let registrar = double.registrar()
        try registrar.take(79)
        double.assigned = .failure(.windowServer(.unanswered))
        #expect(throws: WindowControlError.windowServer(.unanswered)) { try registrar.take(80) }
        expectNoDifference([double.registrations, registrar.registrationAvailability.count], [1, 1])
        expectNoDifference(double.enabled, [])
    }

    @Test func aStartAfterACrashGivesSystemShortcutsTheirFormerState() throws {
        double.enabled = [79, 80]
        let crashed = double.registrar(journal: journal)
        try crashed.take(79)
        try crashed.take(79, 80, 81)
        try #require(double.enabled == [])
        double.registrar(journal: journal).restoreSymbolicHotKeys()
        expectNoDifference(double.enabled, [79, 80])
        withExtendedLifetime(crashed) {}
    }

    @Test func aShortcutThePersonTurnedOffAfterARestartStaysOff() throws {
        let crashed = double.registrar(journal: journal)
        try crashed.take(79)
        let restarted = double.registrar(journal: journal, boot: DesktopFixtures.secondaryUUID)
        expectNoDifference(restarted.restoreSymbolicHotKeys().restored, [])
        expectNoDifference(double.enabled, [])
        withExtendedLifetime(crashed) {}
    }

    @Test func aSystemShortcutThatRefusesWaitsForTheNextTry() throws {
        double.enabled = [79, 80]
        let registrar = double.registrar()
        try registrar.take(79, 80)
        let restored = ([[80], []] as [Set<UInt32>]).map { stuck in
            double.stuck = stuck
            return registrar.restoreSymbolicHotKeys().restored
        }
        expectNoDifference(restored, [[79], [80]])
    }

    @Test(arguments: [false, true]) func aKilledProcessStartsItsRecoveryUnlessItGaveEverythingBack(gaveBack: Bool) async throws {
        let recovered = try NamedPipe("recovered")
        let (journal, pipe) = (self.journal.string, recovered.path.string)
        await #expect(processExitsWith: .signal(SIGKILL)) { [journal = journal as String, pipe = pipe as String, gaveBack] in
            try await MainActor.run {
                let registrar = HotKeyDouble().registrar(journal: FilePath(journal), recovery: ("/bin/sh", ["-c", #"echo ran > "$0""#, pipe]))
                try registrar.remap(.default)
                [registrar].filter { _ in gaveBack }.forEach { registrar in registrar.unregisterAll() }
                withExtendedLifetime(registrar) { _ = kill(getpid(), SIGKILL) }
            }
        }
        let ran = try await recovered.line(within: .seconds(gaveBack ? 1 : 10))
        expectNoDifference(ran, gaveBack ? nil : "ran")
    }
}
