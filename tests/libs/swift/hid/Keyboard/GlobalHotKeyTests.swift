internal import AppKit
internal import AsyncAlgorithms
internal import Carbon.HIToolbox
internal import CustomDump
internal import TestSupport
internal import Testing

@testable internal import Keyboard

// --- [FIXTURES] ------------------------------------------------------------------------

private let commandA = SystemShortcut(keyCode: CGKeyCode(kVK_ANSI_A), modifiers: [.command])
private let commandB = SystemShortcut(keyCode: CGKeyCode(kVK_ANSI_B), modifiers: [.command])
private let inMenus = GlobalHotKey.Options(menu: .appLocalWhileTracking)
private let menu = ObjectIdentifier(NSMenu.self)
private let repeating = GlobalHotKey.Options(repeats: .systemCadence)

@MainActor private final class Host {
    enum Registration: Equatable {
        case register(CGKeyCode)
        case unregister(CGKeyCode)
    }

    let (removals, removal) = AsyncStream<UInt32>.makeStream()

    var installsHandler = true
    var keepsRegistrations = false
    var layouts: [KeyboardLayout] = []
    var queue: [NSEvent] = []
    var refused: Set<SystemShortcut> = []
    var listensLocally = true
    var tracksMenus = true

    private(set) var drain: (@MainActor () -> Void)?
    private(set) var fires: [@MainActor () -> Void] = []
    private(set) var local: (@MainActor (NSEvent) -> Bool)?
    private(set) var log: [Registration] = []

    private var ids: [SystemShortcut: UInt32] = [:]

    func dispatcher() -> HotKeyDispatcher {
        let operations = HotKeyDispatcher.Operations(
            install: { [self] remove in install(&remove) }, register: { [self] shortcut, _, id, unregister in register(shortcut, as: id, &unregister) }, local: { [self] receive in listen(receive) },
            tracking: { [self] observe in track(observe) }, nextEvent: { [self] dequeue in next(dequeuing: dequeue) }, heldModifiers: { [] },
            repeating: { [self] fire in
                fires.append(fire)
                return { @MainActor in }
            }, layouts: { [self] in layouts }, notifications: { AsyncStream { continuation in continuation.finish() } })
        return HotKeyDispatcher(operations: operations)
    }

    @discardableResult func send(_ kind: Int, _ shortcut: SystemShortcut = commandA, to dispatcher: HotKeyDispatcher) -> OSStatus { dispatcher.receive(UInt32(kind), for: ids[shortcut] ?? 0) }

    private func install(_ remove: inout (@MainActor () -> Void)?) -> Int32 {
        remove = installsHandler ? { @MainActor in } : nil
        return OSStatus(noErr)
    }

    private func register(_ shortcut: SystemShortcut, as id: UInt32, _ unregister: inout (@MainActor () -> Int32)?) -> Int32 {
        let isRefused = refused.contains(shortcut)
        ids[shortcut] = id
        log.append(.register(shortcut.keyCode))
        unregister = isRefused ? nil : { @MainActor [self] in withdraw(shortcut, id) }
        return OSStatus(isRefused ? eventHotKeyExistsErr : Int(noErr))
    }

    private func listen(_ receive: @escaping @MainActor (NSEvent) -> Bool) -> (@MainActor () -> Void)? {
        local = listensLocally ? receive : nil
        return listensLocally ? { @MainActor [self] in local = nil } : nil
    }

    private func track(_ observe: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)? {
        drain = tracksMenus ? observe : nil
        return tracksMenus ? { @MainActor [self] in drain = nil } : nil
    }

    private func next(dequeuing isTaken: Bool) -> NSEvent? { isTaken ? queue.removeFirst() : queue.first }

    private func withdraw(_ shortcut: SystemShortcut, _ id: UInt32) -> OSStatus {
        log.append(.unregister(shortcut.keyCode))
        removal.yield(id)
        return OSStatus(keepsRegistrations ? eventInternalErr : Int(noErr))
    }
}

private func keyEvent(_ type: NSEvent.EventType) throws -> NSEvent {
    try #require(
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: .command, timestamp: 1, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false,
            keyCode: UInt16(kVK_ANSI_A)))
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) @MainActor struct GlobalHotKeyTests {
    private let host = Host()
    private let dispatcher: HotKeyDispatcher

    init() { dispatcher = host.dispatcher() }

    private func hotKey(_ trigger: GlobalHotKey.Trigger = .shortcut(commandA), _ options: GlobalHotKey.Options = .init()) throws -> (key: GlobalHotKey, phases: Recorded<GlobalHotKey.Phase>) {
        let phases = Recorded<GlobalHotKey.Phase>()
        return (try GlobalHotKey(trigger, options: options, dispatcher: dispatcher) { phase in phases.append(phase) }, phases)
    }

    // --- [REGISTRATION]

    @Test func aHandlerInstalledWithoutItsReferenceIsRefused() {
        host.installsHandler = false
        #expect(throws: KeyboardError.eventHandler(Int32(paramErr))) { try hotKey() }
        expectNoDifference(host.log, [])
    }

    @Test(arguments: [GlobalHotKey.Trigger.chord(KeyChord(.code(65_535))), .shortcut(SystemShortcut(keyCode: 65_535))]) func theUnmappedCodeIsNeverRegistered(trigger: GlobalHotKey.Trigger) {
        #expect(throws: KeyboardError.unmapped(KeyChord(.code(65_535)))) { try hotKey(trigger) }
        expectNoDifference(host.log, [])
    }

    @Test func oneRefusedTriggerReturnsTheOthers() {
        host.refused = [commandB]
        #expect(throws: KeyboardError.hotKeyRegistration(commandB, Int32(eventHotKeyExistsErr))) { try GlobalHotKey.events(for: [.shortcut(commandA), .shortcut(commandB)], dispatcher: dispatcher) }
        expectNoDifference(host.log, [.register(0), .register(11), .unregister(0)])
    }

    @Test func listenersOfOneShortcutShareItsSharing() throws {
        let (first, _) = try hotKey()
        #expect(throws: KeyboardError.sharingConflict(commandA)) { try hotKey(.shortcut(commandA), .init(sharing: .exclusive)) }
        let (second, _) = try hotKey()
        first.cancel()
        expectNoDifference(host.log, [.register(0)])
        second.cancel()
        expectNoDifference(host.log, [.register(0), .unregister(0)])
        expectNoDifference(second.availability, .cancelled)
        expectNoDifference(second.shortcut, nil)
    }

    @Test func aRegistrationKeptByTheSystemIsRemovedBeforeAnother() throws {
        let (key, phases) = try hotKey()
        host.keepsRegistrations = true
        let suspension = GlobalHotKey.Suspension(dispatcher: dispatcher)
        #expect(host.send(kEventHotKeyPressed, to: dispatcher) == OSStatus(eventNotHandledErr))
        host.keepsRegistrations = false
        suspension.cancel()
        expectNoDifference(host.log, [.register(0), .unregister(0), .unregister(0), .register(0)])
        expectNoDifference(phases.elements, [.availability(.unavailable(Int32(eventInternalErr))), .availability(.registered)])
        expectNoDifference(key.availability, .registered)
    }

    // --- [PRESSES]

    @Test func suspensionsEndAHeldPressAndReturnTogether() throws {
        let (key, phases) = try hotKey()
        host.send(kEventHotKeyPressed, to: dispatcher)
        let (first, second) = (GlobalHotKey.Suspension(dispatcher: dispatcher), GlobalHotKey.Suspension(dispatcher: dispatcher))
        first.cancel()
        first.cancel()
        expectNoDifference(key.availability, .suspended)
        second.cancel()
        host.send(kEventHotKeyReleased, to: dispatcher)
        expectNoDifference(phases.elements, [.pressed, .cancelled, .availability(.suspended), .availability(.registered)])
    }

    @Test func anUnknownEventIsLeftToOtherHandlers() throws {
        let (key, phases) = try hotKey()
        #expect(host.send(99, to: dispatcher) == OSStatus(eventNotHandledErr))
        #expect(host.send(kEventHotKeyPressed, commandB, to: dispatcher) == OSStatus(eventNotHandledErr))
        [kEventHotKeyReleased, kEventHotKeyPressed, kEventHotKeyPressed, kEventHotKeyReleased].forEach { kind in host.send(kind, to: dispatcher) }
        expectNoDifference(phases.elements, [.pressed, .released])
        extendLifetime(key)
    }

    @Test func edgesFromInsideAHandlerKeepTheirOrderAndSkipACancelledListener() throws {
        let (phases, held) = (Recorded<GlobalHotKey.Phase>(), Recorded<GlobalHotKey>())
        let first = try GlobalHotKey(.shortcut(commandA), dispatcher: dispatcher) { [host, dispatcher] phase in
            phases.append(phase)
            held.elements.forEach { key in key.cancel() }
            _ = phase == .pressed ? host.send(kEventHotKeyReleased, to: dispatcher) : nil
        }
        let (second, silent) = try hotKey()
        held.append(second)
        host.send(kEventHotKeyPressed, to: dispatcher)
        expectNoDifference(phases.elements, [.pressed, .released])
        expectNoDifference(silent.elements, [])
        extendLifetime(first)
    }

    @Test func aListenerLeavingFromItsPressHearsOneCancellation() throws {
        let (phases, held) = (Recorded<GlobalHotKey.Phase>(), Recorded<GlobalHotKey>())
        held.append(
            try GlobalHotKey(.shortcut(commandA), dispatcher: dispatcher) { phase in
                phases.append(phase)
                held.elements.forEach { key in key.cancel() }
            })
        [kEventHotKeyPressed, kEventHotKeyReleased].forEach { kind in host.send(kind, to: dispatcher) }
        expectNoDifference(phases.elements, [.pressed, .cancelled])
    }

    @Test func aRepeatTimerEndsWithItsOwnPress() throws {
        let (key, phases) = try hotKey(.shortcut(commandA), repeating)
        let (single, once) = try hotKey()
        [kEventHotKeyPressed, kEventHotKeyReleased, kEventHotKeyPressed].forEach { kind in host.send(kind, to: dispatcher) }
        try #require(host.fires.count == 2)
        host.fires.forEach { fire in fire() }
        expectNoDifference(phases.elements, [.pressed, .released, .pressed, .repeated])
        expectNoDifference(once.elements, [.pressed, .released, .pressed])
        extendLifetime((key, single))
    }

    // --- [MENUS]

    @Test func aMenuKeyIsTakenOnlyAtTheHeadOfTheQueue() throws {
        let (key, phases) = try hotKey(.shortcut(commandA), inMenus)
        let (global, others) = try hotKey(.shortcut(commandB))
        let click = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
        dispatcher.tracking(menu, active: true)
        host.queue = [try #require(click), try keyEvent(.keyDown)]
        host.drain?()
        expectNoDifference(host.queue.count, 2)
        host.queue.removeFirst()
        host.drain?()
        expectNoDifference(host.queue.count, 0)
        dispatcher.deactivate()
        expectNoDifference(phases.elements, [.availability(.appLocalWhileTracking), .pressed, .cancelled])
        expectNoDifference(others.elements, [.availability(.suspended)])
        extendLifetime((key, global))
    }

    @Test func aLateMenuReleaseSparesANewerPress() throws {
        let (key, phases) = try hotKey(.shortcut(commandA), inMenus)
        dispatcher.tracking(menu, active: true)
        #expect(try host.local?(keyEvent(.keyDown)) == true)
        dispatcher.tracking(menu, active: false)
        host.send(kEventHotKeyPressed, to: dispatcher)
        #expect(try host.local?(keyEvent(.keyUp)) == true)
        expectNoDifference(phases.elements, [.availability(.appLocalWhileTracking), .pressed, .cancelled, .availability(.registered), .pressed])
        #expect(host.local == nil)
        extendLifetime(key)
    }

    @Test(arguments: [false, true]) func menuKeysNeedBothMonitors(localInstalled: Bool) throws {
        (host.listensLocally, host.tracksMenus) = (localInstalled, !localInstalled)
        let (key, phases) = try hotKey(.shortcut(commandA), inMenus)
        dispatcher.tracking(menu, active: true)
        expectNoDifference(key.availability, .suspended)
        #expect(host.local == nil)
        #expect(host.drain == nil)
        dispatcher.tracking(menu, active: false)
        expectNoDifference(phases.elements, [.availability(.suspended), .availability(.registered)])
    }

    // --- [LAYOUTS]

    @Test func chordsExchangeKeysWithTheLayoutAndShortcutsStay() throws {
        host.layouts = [layout([kVK_ANSI_Q: "k", kVK_ANSI_W: "l"])]
        let (k, moved) = try hotKey(.chord(KeyChord(.character("k"), [.command])))
        let (l, _) = try hotKey(.chord(KeyChord(.character("l"), [.command])), .init(sharing: .exclusive))
        let (fixed, _) = try hotKey(.shortcut(commandB))
        host.layouts = [layout([kVK_ANSI_Q: "l", kVK_ANSI_W: "k"])]
        dispatcher.retryUnavailable()
        expectNoDifference([k, l, fixed].map { key in key.shortcut?.keyCode }, [CGKeyCode(kVK_ANSI_W), CGKeyCode(kVK_ANSI_Q), CGKeyCode(kVK_ANSI_B)])
        expectNoDifference([k, l, fixed].map(\.availability), [.registered, .registered, .registered])
        expectNoDifference(moved.elements, [])
        let unchanged = host.log.filter { entry in entry == .register(commandB.keyCode) || entry == .unregister(commandB.keyCode) }
        expectNoDifference(unchanged, [.register(commandB.keyCode)])
    }

    @Test func aChordWithoutAKeyWaitsForALayoutThatTypesIt() throws {
        let (key, phases) = try hotKey(.chord(KeyChord(.character("k"), [.command])))
        expectNoDifference(key.availability, .unmapped)
        host.layouts = [layout([kVK_ANSI_Q: "k"])]
        dispatcher.retryUnavailable()
        expectNoDifference(phases.elements, [.availability(.registered)])
    }

    // --- [SEQUENCES]

    @Test func eventsOfNoTriggerEnd() async throws {
        let first = try await GlobalHotKey.events(for: [], dispatcher: dispatcher).first { @Sendable _ in true }
        #expect(first == nil)
    }

    @Test func aSlowReaderFindsEveryEdgeInOrder() async throws {
        let events = try GlobalHotKey.events(for: [.shortcut(commandA), .shortcut(commandB)], options: repeating, dispatcher: dispatcher)
        [commandA, commandB].forEach { shortcut in host.send(kEventHotKeyPressed, shortcut, to: dispatcher) }
        (0..<1_000).forEach { _ in host.fires.forEach { fire in fire() } }
        [commandB, commandA].forEach { shortcut in host.send(kEventHotKeyReleased, shortcut, to: dispatcher) }
        let edges = events.filter { @Sendable event in event.phase != .repeated }.prefix(4)
        let read = await Array(edges)
        let expected: [(SystemShortcut, GlobalHotKey.Phase)] = [(commandA, .pressed), (commandB, .pressed), (commandB, .released), (commandA, .released)]
        expectNoDifference(read, expected.map { shortcut, phase in GlobalHotKey.Event(trigger: .shortcut(shortcut), phase: phase) })
    }

    @Test(arguments: [false, true]) func leavingTheOneReaderReturnsItsRegistrationWhileTheSequenceLives(cancel: Bool) async throws {
        let events = try GlobalHotKey.events(for: [.shortcut(commandA)], dispatcher: dispatcher)
        let reader = Task.immediate { await events.first { @Sendable _ in true } }
        let finish: () -> Void = cancel ? reader.cancel : { host.send(kEventHotKeyPressed, to: dispatcher) }
        finish()
        let first = await reader.value
        expectNoDifference(first?.phase, cancel ? nil : .pressed)
        let removed = await host.removals.first { @Sendable _ in true }
        #expect(removed == 1)
        let second = await events.first { @Sendable _ in true }
        #expect(second == nil)
        expectNoDifference(host.log, [.register(0), .unregister(0)])
    }
}
