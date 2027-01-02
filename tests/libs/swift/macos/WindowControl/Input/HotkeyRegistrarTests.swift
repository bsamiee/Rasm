internal import AppKit
internal import Concurrency
internal import CoreGraphics
internal import CoreHID
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import Keyboard
internal import Pointer
internal import Processes
internal import Synchronization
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
    var beforeSubmission: () -> Void = {}
    var afterSubmission: () -> Void = {}
    private let bootID = UUID()
    var submissions = 0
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
            replaceKeyMappings: { [self] changes, allowingUnset, beforeWrite throws(KeyboardError) in
                let current = try KeyboardError.require(mapped ?? (allowingUnset ? [:] : nil), or: .mappingUnavailable)
                let previous = Dictionary(uniqueKeysWithValues: changes.keys.map { source in (source, current[source, default: []]) })
                try changes.forEach { source, change throws(KeyboardError) in try KeyboardError.require(change.expected == nil || change.expected == previous[source], .mappingConflict(source)) }
                beforeSubmission()
                try beforeWrite()
                submissions += 1
                try KeyboardError.require(write != .refused, .mappingRefused)
                mapped = current.merging(changes.mapValues(\.replacement)) { _, next in next }.filter { _, destinations in !destinations.isEmpty }
                afterSubmission()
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

    func registrar(journal: FilePath? = nil, recovery: (executable: FilePath, arguments: [String])? = nil, boot: UUID? = nil, clock: HeldClock = .stopped) -> HotkeyRegistrar {
        HotkeyRegistrar(broadcast: events, client: client, journal: journal, recovery: recovery, boot: boot ?? bootID, clock: clock)
    }

    func trigger(_ shortcut: SystemShortcut, _ phase: GlobalHotKey.Phase = .pressed) { active[shortcut]?.handler(phase) }

    func delivered(during work: () throws -> Void) async rethrows -> [InputEvent] { try await events.delivered(during: work).filter { event in event != .hotKeyAvailabilityChanged } }
}

extension HotkeyRegistrar {
    @discardableResult fileprivate func configure(_ links: BindingLink<KeyChord>...) throws(WindowControlError) -> [BindingLink<SystemShortcut>] {
        try configure(bindings: BindingStore(bindings: links))
    }

    @discardableResult fileprivate func configure(bindings: BindingStore<KeyChord>) throws(WindowControlError) -> [BindingLink<SystemShortcut>] {
        var input = WindowSettings.Input()
        (input.userKeyMapping, input.reservedShortcutCacheTTL) = (nil, .zero)
        return try configure(bindings: bindings, input: input, layouts: []).bindings
    }

    fileprivate func take(_ codes: CGKeyCode...) throws(WindowControlError) {
        try configure(bindings: BindingStore(bindings: codes.map { code in BindingLink(trigger: KeyChord(.code(code), [.control]), command: .tile(.flatten), allowsReservedShortcut: true) }))
    }
}

private func link(_ key: Key, _ command: WindowCommand = .tile(.flatten), id: UUID = UUID()) -> BindingLink<KeyChord> { BindingLink(trigger: KeyChord(key, [.control]), command: command, id: id) }

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct HotkeyRegistrarTests {
    enum Write { case accepted, refused, unread }

    private nonisolated static let (capsLock, escape, f19) = (HIDUsage.keyboardOrKeypad(.keyboardCapsLock), HIDUsage.keyboardOrKeypad(.keyboardEscape), HIDUsage.keyboardOrKeypad(.keyboardF19))
    private nonisolated static let remapping = UserKeyMappings.Policy(source: capsLock, destination: .keyboardOrKeypad(.keyboardF18))

    private let double = HotKeyDouble()
    private let journal: FilePath

    init() throws { journal = try TemporaryFolder.current.path.appending("overrides.json") }

    // --- [BINDINGS]

    @Test func aCommittedJournalKeepsTheOtherWritersChangeAfterAFailedFlush() throws(any Error) {
        let boot = UUID()
        let path = journal
        let owner = SystemOverrideJournal(at: path, boot: boot, recovery: nil) { file, value throws(FileError) in
            try file.write(value)
            throw .replacementCommitted(path, .ioError)
        }
        let keys = [SystemShortcut.Reservation(id: 27, wasEnabled: true)]
        try owner.record(\.symbolicHotKeys, as: keys, isIntent: true)
        let other = SystemOverrideJournal(at: path, boot: boot, recovery: nil)
        expectNoDifference(try other.pending().symbolicHotKeys, keys)
        let mappings = [UserKeyMappings.Claim(source: 1, stage: .submitted(2), previous: [3])]
        try other.record(\.keyMappings, as: mappings)
        try other.record(\.symbolicHotKeys, as: [])
        expectNoDifference(try owner.pending(), SystemOverrides(boot: boot, keyMappings: mappings))
    }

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

    @Test func aFailedLayoutReadKeepsTheKeysThatFollowNoLayout() async throws {
        let (id, registrar) = (UUID(), double.registrar())
        let fixed = link(.code(18), id: id)
        let typed = link(.character("q"), id: id)
        let declared = BindingStore(bindings: [fixed, typed])
        let configured = try registrar.configure(fixed, link(.code(12), id: id))
        let physical = try fixed.resolved(on: [])
        let character = try #require(configured.last)
        let delivered = await double.delivered {
            double.trigger(character.trigger)
            #expect(throws: WindowControlError.keyLayout(.unmapped(typed.trigger))) { try registrar.configure(bindings: declared) }
            let retained = registrar.retainPhysicalBindings(BindingStore(bindings: configured), declared: declared)
            expectNoDifference(retained.bindings, [physical])
            expectNoDifference(Array(double.active.keys), [physical.trigger])
            double.trigger(character.trigger, .released)
            double.trigger(physical.trigger)
        }
        expectNoDifference(delivered, [.hotKey(character, phase: .pressed), .hotKey(character, phase: .cancelled), .hotKey(physical, phase: .pressed)])
    }

    @Test(arguments: [(0, [1, 2, 3]), (100, [1, 1, 2])]) func reservedShortcutsAreReadOncePerChangeWhenTheirCacheExpires(ttl: Int, expected: [Int]) throws {
        let clock = HeldClock()
        let registrar = double.registrar(clock: clock)
        var input = WindowSettings.Input()
        (input.userKeyMapping, input.reservedShortcutCacheTTL) = (nil, .milliseconds(ttl))
        let links = ([123, 124, 126] as [CGKeyCode]).map { code in link(.code(code)) }
        let reads = try [0, 99, 1].enumerated().map { index, delta in
            clock.advance(by: .milliseconds(delta))
            _ = try registrar.configure(bindings: BindingStore(bindings: Array(links.prefix(index + 1))), input: input, layouts: [])
            return double.reservedReads
        }
        expectNoDifference(reads, expected)
    }

    // --- [KEY_MAPPINGS]

    @Test(arguments: [false, true], [false, true]) func anInterruptedMappingIsRecoveredOnlyIfSubmitted(submitted: Bool, cancelled: Bool) async throws {
        let owner = double.registrar(journal: journal)
        defer { extendLifetime(owner) }
        let current = Mutex(true)
        let interrupt: () -> Void = cancelled ? { Task.cancelCurrent() } : { current.withLock { $0 = false } }
        double.beforeSubmission = submitted ? {} : interrupt
        double.afterSubmission = submitted ? interrupt : {}
        let outcome = await Task { @MainActor in WindowControlError.failure { () throws(WindowControlError) in try owner.remap(Self.remapping, whileCurrent: { current.withLock(\.self) }) } }.value
        double.beforeSubmission = {}
        double.afterSubmission = {}
        expectNoDifference(outcome, cancelled ? .cancelled : .keyLayout(.mappingUnavailable))
        expectNoDifference(double.submissions, submitted ? 1 : 0)
        expectNoDifference(double.mapped, submitted ? [Self.capsLock: [Self.remapping.destination]] : [:])
        let recovered = double.registrar(journal: journal)
        expectNoDifference(recovered.unregisterAll(), nil)
        expectNoDifference(double.submissions, submitted ? 2 : 0)
        expectNoDifference(double.mapped, [:])
    }

    @Test func unregisteringGivesTheKeyItsFormerMeaningAlone() throws {
        double.mapped = [Self.capsLock: [Self.f19], Self.f19: [Self.capsLock]]
        let registrar = double.registrar()
        try registrar.remap(Self.remapping)
        expectNoDifference(double.mapped, [Self.capsLock: [Self.remapping.destination], Self.f19: [Self.capsLock]])
        registrar.unregisterAll()
        expectNoDifference(double.mapped, [Self.capsLock: [Self.f19], Self.f19: [Self.capsLock]])
    }

    @Test func aMappingLostWithItsKeyboardReturnsWithTheNextOne() throws {
        double.mapped = nil
        let registrar = double.registrar()
        try registrar.remap(Self.remapping)
        try registrar.setKeyboardServicePresent(false)
        double.mapped = nil
        try registrar.setKeyboardServicePresent(true)
        try registrar.remap(Self.remapping)
        expectNoDifference(double.mapped, [Self.capsLock: [Self.remapping.destination]])
        double.mapped = nil
        #expect(throws: WindowControlError.keyLayout(.mappingUnavailable)) { try registrar.remap(Self.remapping) }
    }

    @Test func aMappingThePersonDeletedStaysDeletedUntilThePolicyChanges() throws {
        let registrar = double.registrar()
        try registrar.remap(Self.remapping)
        double.mapped = [:]
        try registrar.setKeyboardServicePresent(true)
        try registrar.remap(Self.remapping)
        expectNoDifference(double.mapped, [:])
        try registrar.remap(nil)
        try registrar.remap(Self.remapping)
        expectNoDifference(double.mapped, [Self.capsLock: [Self.remapping.destination]])
    }

    @Test(arguments: [Self.remapping, nil]) func aStartAfterACrashGivesTheKeyItsFormerMeaning(next: UserKeyMappings.Policy?) throws {
        let crashed = double.registrar(journal: journal)
        try crashed.remap(Self.remapping)
        let relaunched = double.registrar(journal: journal)
        try relaunched.remap(next)
        relaunched.unregisterAll()
        expectNoDifference(double.mapped, [:])
        extendLifetime(crashed)
    }

    @Test(
        arguments: [(.refused, .mappingRefused, Self.remapping.destination), (.unread, .mappingReadback(previous: [Self.capsLock: [Self.remapping.destination]], cause: .mappingUnavailable), Self.f19)]
            as [(Write, KeyboardError, HIDUsage)]) func aStartAfterAFailedChangeGivesTheKeyBackFromWhateverItWasLeftAs(write: Write, refusal: KeyboardError, standing: HIDUsage) throws
    {
        double.mapped = [Self.capsLock: [Self.escape]]
        let crashed = double.registrar(journal: journal)
        try crashed.remap(Self.remapping)
        double.write = write
        #expect(throws: WindowControlError.keyLayout(refusal)) { try crashed.remap(UserKeyMappings.Policy(source: Self.capsLock, destination: Self.f19)) }
        expectNoDifference(double.mapped, [Self.capsLock: [standing]])
        double.write = .accepted
        double.registrar(journal: journal).unregisterAll()
        expectNoDifference(double.mapped, [Self.capsLock: [Self.escape]])
        extendLifetime(crashed)
    }

    @Test func aStartAfterACrashLeavesAKeyThePersonRemappedSince() throws {
        let crashed = double.registrar(journal: journal)
        try crashed.remap(Self.remapping)
        double.mapped = [Self.capsLock: [Self.f19]]
        double.registrar(journal: journal).unregisterAll()
        expectNoDifference(double.mapped, [Self.capsLock: [Self.f19]])
        extendLifetime(crashed)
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
        extendLifetime(crashed)
    }

    @Test func aShortcutThePersonTurnedOffAfterARestartStaysOff() throws {
        let crashed = double.registrar(journal: journal)
        try crashed.take(79)
        let restarted = double.registrar(journal: journal, boot: UUID())
        expectNoDifference(restarted.restoreSymbolicHotKeys().restored, [])
        expectNoDifference(double.enabled, [])
        extendLifetime(crashed)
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
        let recovered = try TemporaryFolder.current.url.appending(component: "recovered")
        let path = recovered.path(percentEncoded: false)
        _ = try await #require(processExitsWith: .signal(SIGKILL)) { [journal = journal.string as String, path = path as String, gaveBack] in
            let (registrar, cancelled) = try await MainActor.run {
                let scope = ProcessInstance.Scope.children(of: try .current())
                let children = try Set(ProcessInstance.all(in: scope))
                let registrar = HotKeyDouble().registrar(journal: FilePath(journal), recovery: ("/usr/bin/touch", [path]))
                try registrar.remap(HotkeyRegistrarTests.remapping)
                let spawned = try Set(ProcessInstance.all(in: scope)).subtracting(children)
                let watchdog = try #require(spawned.count == 1 ? spawned.first : nil)
                try #require((gaveBack ? registrar : nil)?.unregisterAll() == nil)
                return (registrar, gaveBack ? watchdog : nil)
            }
            _ = try await cancelled?.waitForExit()
            withExtendedLifetime(registrar) { _ = kill(getpid(), SIGKILL) }
        }
        let wait = gaveBack ? nil : TemporaryFolder.waitForFile(at:)
        try await wait?(recovered)
        expectNoDifference(FileManager.default.fileExists(atPath: path), !gaveBack)
    }
}
