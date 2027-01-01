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
        case register(SystemShortcut)
        case unregister(SystemShortcut)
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
    private(set) var ids: [SystemShortcut: UInt32] = [:]

    func dispatcher() -> HotKeyDispatcher {
        let operations = HotKeyDispatcher.Operations(
            install: { [self] remove in
                remove = installsHandler ? { @MainActor in } : nil
                return OSStatus(noErr)
            },
            register: { [self] shortcut, _, id, unregister in
                ids[shortcut] = id
                log.append(.register(shortcut))
                unregister =
                    refused.contains(shortcut)
                    ? nil
                    : { @MainActor [self] in
                        log.append(.unregister(shortcut))
                        removal.yield(id)
                        return OSStatus(keepsRegistrations ? eventInternalErr : Int(noErr))
                    }
                return unregister == nil ? OSStatus(eventHotKeyExistsErr) : OSStatus(noErr)
            },
            local: { [self] receive in
                local = listensLocally ? receive : nil
                return listensLocally ? { @MainActor [self] in local = nil } : nil
            },
            tracking: { [self] observe in
                drain = tracksMenus ? observe : nil
                return tracksMenus ? { @MainActor [self] in drain = nil } : nil
            }, nextEvent: { [self] dequeue in dequeue ? queue.removeFirst() : queue.first }, heldModifiers: { [] },
            repeating: { [self] fire in
                fires.append(fire)
                return { @MainActor in }
            }, layouts: { [self] in layouts }, notifications: { AsyncStream { continuation in continuation.finish() } })
        return HotKeyDispatcher(operations: operations)
    }
}

private func keyEvent(_ type: NSEvent.EventType) throws -> NSEvent {
    try #require(
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: .command, timestamp: 1, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false,
            keyCode: commandA.keyCode))
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) @MainActor struct GlobalHotKeyTests {
    private let host = Host()
    private let dispatcher: HotKeyDispatcher

    init() { dispatcher = host.dispatcher() }

    @discardableResult private func send(_ kind: Int, _ shortcut: SystemShortcut = commandA) -> OSStatus { dispatcher.receive(UInt32(kind), for: host.ids[shortcut] ?? 0) }

    private func hotKey(_ trigger: GlobalHotKey.Trigger = .shortcut(commandA), _ options: GlobalHotKey.Options = .init()) throws -> (key: GlobalHotKey, phases: Recorded<GlobalHotKey.Phase>) {
        let phases = Recorded<GlobalHotKey.Phase>()
        return (try GlobalHotKey(trigger, options: options, dispatcher: dispatcher, handler: phases.append), phases)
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
        expectNoDifference(host.log, [.register(commandA), .register(commandB), .unregister(commandA)])
    }

    @Test func listenersOfOneShortcutShareItsSharing() throws {
        let (first, _) = try hotKey()
        #expect(throws: KeyboardError.sharingConflict(commandA)) { try hotKey(.shortcut(commandA), .init(sharing: .exclusive)) }
        let (second, _) = try hotKey()
        first.cancel()
        expectNoDifference(host.log, [.register(commandA)])
        second.cancel()
        expectNoDifference(host.log, [.register(commandA), .unregister(commandA)])
        expectNoDifference(second.availability, .cancelled)
        expectNoDifference(second.shortcut, nil)
    }

    @Test func aRegistrationKeptByTheSystemIsRemovedBeforeAnother() throws {
        let (key, phases) = try hotKey()
        host.keepsRegistrations = true
        let suspension = GlobalHotKey.Suspension(dispatcher: dispatcher)
        #expect(send(kEventHotKeyPressed) == OSStatus(eventNotHandledErr))
        host.keepsRegistrations = false
        suspension.cancel()
        expectNoDifference(host.log, [.register(commandA), .unregister(commandA), .unregister(commandA), .register(commandA)])
        expectNoDifference(phases.elements, [.availability(.unavailable(Int32(eventInternalErr))), .availability(.registered)])
        expectNoDifference(key.availability, .registered)
    }

    // --- [PRESSES]

    @Test func suspensionsEndAHeldPressAndReturnTogether() throws {
        let (key, phases) = try hotKey()
        send(kEventHotKeyPressed)
        let (first, second) = (GlobalHotKey.Suspension(dispatcher: dispatcher), GlobalHotKey.Suspension(dispatcher: dispatcher))
        first.cancel()
        first.cancel()
        expectNoDifference(key.availability, .suspended)
        second.cancel()
        send(kEventHotKeyReleased)
        expectNoDifference(phases.elements, [.pressed, .cancelled, .availability(.suspended), .availability(.registered)])
    }

    @Test func anUnknownEventIsLeftToOtherHandlers() throws {
        let (key, phases) = try hotKey()
        #expect(send(99) == OSStatus(eventNotHandledErr))
        #expect(send(kEventHotKeyPressed, commandB) == OSStatus(eventNotHandledErr))
        [kEventHotKeyReleased, kEventHotKeyPressed, kEventHotKeyPressed, kEventHotKeyReleased].forEach { kind in send(kind) }
        expectNoDifference(phases.elements, [.pressed, .released])
        extendLifetime(key)
    }

    @Test func edgesFromInsideAHandlerKeepTheirOrderAndSkipACancelledListener() throws {
        let (phases, held) = (Recorded<GlobalHotKey.Phase>(), Recorded<GlobalHotKey>())
        let first = try GlobalHotKey(.shortcut(commandA), dispatcher: dispatcher) { phase in
            phases.append(phase)
            held.elements.forEach { key in key.cancel() }
            _ = phase == .pressed ? send(kEventHotKeyReleased) : nil
        }
        let (second, silent) = try hotKey()
        held.append(second)
        send(kEventHotKeyPressed)
        expectNoDifference(phases.elements, [.pressed, .released])
        expectNoDifference(silent.elements, [])
        extendLifetime(first)
    }

    @Test func aListenerLeavingFromItsPressHearsOneCancellation() throws {
        let (phases, held) = (Recorded<GlobalHotKey.Phase>(), Recorded<GlobalHotKey>())
        held.append(
            try GlobalHotKey(.shortcut(commandA), dispatcher: dispatcher) { [weak held] phase in
                phases.append(phase)
                held?.elements.first?.cancel()
            })
        [kEventHotKeyPressed, kEventHotKeyReleased].forEach { kind in send(kind) }
        expectNoDifference(phases.elements, [.pressed, .cancelled])
        extendLifetime(held)
    }

    @Test func aRepeatTimerEndsWithItsOwnPress() throws {
        let (key, phases) = try hotKey(.shortcut(commandA), repeating)
        let (single, once) = try hotKey()
        [kEventHotKeyPressed, kEventHotKeyReleased, kEventHotKeyPressed].forEach { kind in send(kind) }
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
        send(kEventHotKeyPressed)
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
        let unchanged = host.log.filter { entry in entry == .register(commandB) || entry == .unregister(commandB) }
        expectNoDifference(unchanged, [.register(commandB)])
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
        let keys = [commandA, commandB]
        let events = try GlobalHotKey.events(for: keys.map(GlobalHotKey.Trigger.shortcut), options: repeating, dispatcher: dispatcher)
        keys.forEach { shortcut in send(kEventHotKeyPressed, shortcut) }
        (0..<1_000).forEach { _ in host.fires.forEach { fire in fire() } }
        keys.reversed().forEach { shortcut in send(kEventHotKeyReleased, shortcut) }
        let expected = [GlobalHotKey.Phase.pressed, .repeated, .released].flatMap { phase in
            (phase == .released ? keys.reversed() : keys).map { GlobalHotKey.Event(trigger: .shortcut($0), phase: phase) }
        }
        let read = await Array(events.prefix(expected.count))
        expectNoDifference(read, expected)
    }

    @Test(arguments: [false, true]) func leavingTheOneReaderReturnsItsRegistrationWhileTheSequenceLives(cancel: Bool) async throws {
        let events = try GlobalHotKey.events(for: [.shortcut(commandA)], dispatcher: dispatcher)
        let reader = Task.immediate { await events.first { @Sendable _ in true } }
        let finish: () -> Void = cancel ? reader.cancel : { send(kEventHotKeyPressed) }
        finish()
        let first = await reader.value
        expectNoDifference(first?.phase, cancel ? nil : .pressed)
        let removed = await host.removals.first { @Sendable _ in true }
        #expect(removed == 1)
        let second = await events.first { @Sendable _ in true }
        #expect(second == nil)
        expectNoDifference(host.log, [.register(commandA), .unregister(commandA)])
    }
}
