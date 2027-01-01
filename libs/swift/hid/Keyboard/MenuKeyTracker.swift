internal import AppKit

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class MenuKeyTracker {
    private struct Observation {
        let event: NSEvent
        let keys: PhysicalKeys
        let prior: SystemShortcut?
        let claim: (phase: GlobalHotKey.Phase, shortcut: SystemShortcut)?
    }

    private(set) var isListening = false

    private let operations: HotKeyDispatcher.Operations
    private let accepts: @MainActor (SystemShortcut) -> Bool
    private let send: @MainActor (GlobalHotKey.Phase, SystemShortcut) -> Void
    private var keys = PhysicalKeys()
    private var pending: Observation?
    private var claims: [CGKeyCode: SystemShortcut] = [:] { didSet { track(isListening) } }
    private var stop: (@MainActor () -> Void)?

    init(operations: HotKeyDispatcher.Operations, accepts: @escaping @MainActor (SystemShortcut) -> Bool, send: @escaping @MainActor (GlobalHotKey.Phase, SystemShortcut) -> Void) {
        (self.operations, self.accepts, self.send) = (operations, accepts, send)
    }

    isolated deinit { stop?() }

    // --- [MONITORS]

    func track(_ active: Bool) {
        switch (stop, active || !claims.isEmpty) {
        case (nil, true):
            keys = PhysicalKeys(modifiers: operations.heldModifiers())
            stop = installed()
        case (.some, false):
            pending = nil
            keys = PhysicalKeys()
            stop.take()?()
        default: break
        }
        isListening = active && stop != nil
    }

    private func installed() -> (@MainActor () -> Void)? {
        operations.local { [weak self] event in self?.takes(event) == true }.flatMap { local in
            switch operations.tracking({ [weak self] in self?.drain() }) {
            case let tracking?:
                return { @MainActor in
                    local()
                    tracking()
                }
            case nil:
                local()
                return nil
            }
        }
    }

    private func takes(_ event: NSEvent) -> Bool {
        let passed = pending?.event === event
        commit(pending.take())
        let current = passed ? nil : observation(of: event)
        commit(current)
        return current?.claim != nil
    }

    private func drain() {
        sequence(state: ()) { [self] _ -> Observation? in
            let event = operations.nextEvent(false)
            switch event {
            case let event? where pending?.event === event: return nil
            default:
                commit(pending.take())
                let observed = event.flatMap(observation(of:))
                pending = observed?.claim == nil ? observed : nil
                return observed?.claim != nil && operations.nextEvent(true) === event ? observed : nil
            }
        }.forEach { observed in commit(observed) }
    }

    // --- [CLAIMS]

    private func observation(of event: NSEvent) -> Observation? {
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged: break
        default: return nil
        }
        var next = keys
        let key = event.keyCode
        next.updateModifiers(keyCode: key, flags: event.modifierFlags, isFlagsChanged: event.type == .flagsChanged)
        let prior = event.type == .keyDown && !event.isARepeat ? claims[key] : nil
        let claim: (GlobalHotKey.Phase, SystemShortcut)?
        switch event.type {
        case .keyDown where event.isARepeat: claim = next.hardwareKey(for: key).flatMap { claims[$0] }.map { (.repeated, $0) }
        case .keyDown:
            _ = prior == nil ? nil : next.release(key)
            let pressed = next.press(key) && isListening ? SystemShortcut(event: event, functionHeld: next.modifiers.contains(.function)) : nil
            claim = pressed.flatMap { pressed in [pressed, pressed.ignoringCapsLock].first(where: accepts) }.map { (.pressed, $0) }
        case .keyUp: claim = next.release(key).flatMap { claims[$0] }.map { (.released, $0) }
        default: claim = nil
        }
        return Observation(event: event, keys: next, prior: prior, claim: claim)
    }

    private func commit(_ observed: Observation?) {
        func take(_ claim: (GlobalHotKey.Phase, SystemShortcut)?) {
            switch claim {
            case (let phase, let shortcut)?:
                claims[shortcut.keyCode] = phase == .released ? nil : shortcut
                send(phase, shortcut)
            case nil: break
            }
        }
        keys = observed?.keys ?? keys
        take(observed?.prior.map { (.released, $0) })
        take(observed?.claim)
    }

    // --- [CLEANUP]

    func cancel() {
        pending = nil
        keys.releaseAll()
        claims.removeAll()
    }
}
